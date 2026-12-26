import Foundation

struct VMHomebrewCatalog: Sendable {
    typealias Entry = GuestHomebrewSearch.Entry
    typealias Kind = GuestPackageRequest.HomebrewKind

    struct Snapshot: Codable, Sendable {
        let updated: Date
        let entries: [Entry]
        var fresh: Bool { (0..<86_400).contains(-updated.timeIntervalSinceNow) }

        func search(_ query: String) -> GuestHomebrewSearch {
            .search(query, in: entries, updated: updated, fresh: fresh)
        }
    }

    private struct Formula: Decodable {
        struct Versions: Decodable { let stable: String? }
        let name: String
        let tap: String
        let desc: String?
        let versions: Versions
    }

    private struct Cask: Decodable {
        let token: String
        let tap: String
        let name: [String]
        let desc: String?
        let version: String?
    }

    let library: VMLibrary
    private var cache: URL { library.root.appending(path: ".homebrew-catalog.json") }
    private var lock: URL { library.root.appending(path: ".homebrew-catalog.lock") }
    private static let unavailable = AgentVMError("Homebrew catalog unavailable. Refresh on the Mac and try again.")

    static func entries(_ data: Data, kind: Kind) throws -> [Entry] {
        let decoder = JSONDecoder()
        let result: [Entry]
        switch kind {
        case .formula:
            let formulae = try decoder.decode([Formula].self, from: data)
            guard formulae.allSatisfy({ $0.tap == "homebrew/core" }) else { throw unavailable }
            result = formulae.map {
                .init(kind: kind, name: $0.name, version: version($0.versions.stable), summary: text($0.desc))
            }
        case .cask:
            let casks = try decoder.decode([Cask].self, from: data)
            guard casks.allSatisfy({ $0.tap == "homebrew/cask" }) else { throw unavailable }
            result = casks.map {
                let description = [$0.name.first, $0.desc].compactMap { $0 }.joined(separator: " · ")
                return .init(kind: kind, name: $0.token, version: version($0.version), summary: text(description))
            }
        }
        guard !result.isEmpty, result.count < 50_000, Set(result.map(\.name)).count == result.count else {
            throw unavailable
        }
        guard result.allSatisfy(\.isValid) else { throw unavailable }
        return result
    }

    private static func version(_ text: String?) -> String? {
        guard let text, !text.isEmpty, text.utf8.count <= 96, !text.contains(where: \.isNewline) else { return nil }
        return text
    }

    private static func text(_ value: String?) -> String {
        let clean = (value ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return String(clean.prefix(90))
    }

    func read() throws -> Snapshot {
        let (file, size) = try GuestDeveloperToolsJob.openFile(cache)
        defer { try? file.close() }
        guard size <= 16 * 1024 * 1024, let data = try file.read(upToCount: Int(size)), data.count == size
        else { throw Self.unavailable }
        let snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
        guard snapshot.entries.contains(where: { $0.kind == .formula }),
            snapshot.entries.contains(where: { $0.kind == .cask }), snapshot.entries.allSatisfy(\.isValid)
        else { throw Self.unavailable }
        return snapshot
    }

    func validate(_ request: GuestPackageRequest) throws {
        guard let snapshot = try? read(), snapshot.fresh else { throw Self.unavailable }
        guard snapshot.entries.contains(where: { $0.request == request }) else {
            throw AgentVMError("This Homebrew selection changed. Search again before installing.")
        }
    }

    func publish(_ snapshot: Snapshot) throws {
        guard snapshot.entries.contains(where: { $0.kind == .formula }),
            snapshot.entries.contains(where: { $0.kind == .cask })
        else { throw Self.unavailable }
        try library.write(snapshot, to: cache)
    }

    func search(_ query: String, refresh: Bool) async -> GuestHomebrewSearch {
        let existing = try? read()
        if let existing, !refresh, existing.fresh { return existing.search(query) }
        do {
            return try await update(previous: existing?.updated).search(query)
        } catch {
            if let existing { return existing.search(query) }
            return .search(query, in: [], updated: nil, fresh: false)
        }
    }

    private func update(previous: Date?) async throws -> Snapshot {
        try library.requireOwnedDirectory(library.root)
        let deadline = ContinuousClock.now + .seconds(45)
        while .now < deadline {
            try Task.checkCancellation()
            if let current = try? read(), current.updated != previous, current.fresh { return current }
            if let lease = try VMFileLock.tryAcquire(at: lock) {
                defer { lease.release() }
                if let current = try? read(), current.updated != previous, current.fresh { return current }
                let formulae = try await fetch(.formula)
                let casks = try await fetch(.cask)
                let snapshot = Snapshot(updated: Date(), entries: formulae + casks)
                try publish(snapshot)
                return snapshot
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw Self.unavailable
    }

    private func fetch(_ kind: Kind) async throws -> [Entry] {
        let source = URL(string: "https://formulae.brew.sh/api/\(kind.rawValue).json")!
        let file = library.root.appending(path: ".homebrew-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let maximum: Int64 = 64 * 1024 * 1024
        try await VMRestoreImageDownload.fetch(
            from: source, to: file, requiredHost: "formulae.brew.sh", maximumBytes: maximum, report: { _ in })
        let (handle, size) = try GuestDeveloperToolsJob.openFile(file)
        defer { try? handle.close() }
        guard size <= maximum, let data = try handle.read(upToCount: Int(size)), data.count == size
        else { throw Self.unavailable }
        return try Self.entries(data, kind: kind)
    }
}
