import Foundation

extension VMInstallerLibrary {
    struct Policy: Codable, Equatable, Sendable {
        var pinned: Set<String> = []
        var keep: [String: Int] = [:]
    }

    struct Storage: Equatable, Sendable {
        struct Version: Identifiable, Equatable, Sendable {
            let item: GuestInstallerItem
            let origin: String
            let pinned: Bool
            let protection: [String]
            let offer: GuestCodexOffer?
            let file: URL
            let identity: Identity

            var id: String { item.id }
            var canRemove: Bool { offer != nil && !pinned && protection.isEmpty }
        }

        struct Product: Identifiable, Equatable, Sendable {
            let id: String
            let versions: [Version]
            var bytes: Int64 { versions.reduce(0) { $0 + $1.item.bytes } }

            func candidates(keeping count: Int) -> [Version] {
                guard count > 0 else { return [] }
                var retained = Set<String>()
                var removed: [Version] = []
                for version in versions {
                    guard let release = version.item.version else { continue }
                    if retained.count < count { retained.insert(release) }
                    if !retained.contains(release), version.canRemove,
                        versions.filter({ $0.item.version == release }).count == 1
                    {
                        removed.append(version)
                    }
                }
                return removed
            }
        }

        let products: [Product]
        let policy: Policy
        var bytes: Int64 { products.reduce(0) { $0 + $1.bytes } }
    }

    private var policyFile: URL { managedState.appending(path: "retention.json") }

    func manualReceiptFile(_ id: String) -> URL { managedState.appending(path: "manual-\(id).json") }

    private func retirementFile(_ id: String) -> URL { managedState.appending(path: "retired-\(id)") }

    func checkSelection(_ id: String) throws {
        guard GuestDeveloperToolsJob.isDigest(id), !FileManager.default.fileExists(atPath: retirementFile(id).path)
        else { throw AgentVMError("This installer was removed. Refresh and choose again.") }
    }

    private func readPolicy() throws -> Policy {
        do {
            let policy = try library.read(Policy.self, from: policyFile)
            guard policy.keep.values.allSatisfy({ (1...100).contains($0) }) else {
                throw AgentVMError("Could not verify installer retention settings.")
            }
            return policy
        } catch CocoaError.fileReadNoSuchFile {
            return Policy()
        }
    }

    func setPin(_ id: String, pinned: Bool) throws {
        try prepareManagedState()
        let lock = try VMFileLock(at: storageLock, wait: true)
        defer { lock.release() }
        var policy = try readPolicy()
        if pinned {
            policy.pinned.insert(id)
        } else {
            policy.pinned.remove(id)
        }
        try library.write(policy, to: policyFile)
    }

    func storage() throws -> Storage {
        try prepareManagedState()
        let entries = try entries()
        let versions = entries.map { entry in
            let item = entry.item
            let offer = managedOffer(for: entry)
            let imported = (try? library.read(GuestInstallerItem.self, from: manualReceiptFile(item.id))) == item
            let origin = offer != nil ? "Downloaded" : (imported ? "Imported" : "Origin unknown")
            return (entry, offer, origin)
        }
        let lock = try VMFileLock(at: storageLock, wait: true)
        defer { lock.release() }
        let policy = try readPolicy()
        let references = try protectedItems()
        let rows = try versions.map { entry, offer, origin in
            let item = entry.item
            var protection = references.compactMap { $0.reason(for: item) }
            if try isInUse(item) { protection.append("In use") }
            return Storage.Version(
                item: item, origin: origin, pinned: policy.pinned.contains(item.id), protection: protection,
                offer: offer, file: entry.url, identity: entry.identity)
        }
        let grouped = Dictionary(grouping: rows, by: { $0.item.product })
        var products: [Storage.Product] = []
        for (product, versions) in grouped {
            let ordered = versions.sorted { GuestInstallerItem.precedes($0.item, $1.item) }
            products.append(Storage.Product(id: product, versions: ordered))
        }
        products.sort { $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes }
        return Storage(products: products, policy: policy)
    }

    private struct Reference {
        let name: String
        let job: GuestInstallationQueue.Job

        func reason(for item: GuestInstallerItem) -> String? {
            let sameRelease = job.offer != nil && item.kind == .codex && job.offer?.version == item.version
            let same = job.media?.id == item.id || sameRelease
            let latest = job.latestCompatible == true && job.media == nil && item.kind == .codex
            guard same || latest else { return nil }
            return job.state == .running || job.state == .downloading ? "In use by \(name)" : "Queued for \(name)"
        }
    }

    private func protectedItems() throws -> [Reference] {
        try library.records().flatMap { record in
            let queue = try VMInstallationQueueStore(library: library, vm: record.id).read()
            return queue.jobs.filter { $0.state != .verified && $0.state != .canceled }.map {
                Reference(name: record.name, job: $0)
            }
        }
    }

    private func isInUse(_ item: GuestInstallerItem) throws -> Bool {
        let files = try FileManager.default.contentsOfDirectory(at: managedState, includingPropertiesForKeys: nil)
        return files.contains { $0.lastPathComponent.hasPrefix("use-\(item.id)-") && VMFileLock.isHeld(at: $0) }
    }

    func lease(_ item: String) throws -> VMFileLock {
        guard GuestDeveloperToolsJob.isDigest(item) else { throw AgentVMError("Choose a valid installer.") }
        try prepareManagedState()
        let lock = try VMFileLock(at: storageLock, wait: true)
        defer { lock.release() }
        try checkSelection(item)
        return try VMFileLock(at: managedState.appending(path: "use-\(item)-\(UUID())"))
    }

    func applyRetention(
        preview: Storage, product: String, keeping count: Int, automatic: Bool, protecting: String? = nil
    ) throws {
        guard (1...100).contains(count), let group = preview.products.first(where: { $0.id == product })
        else { throw AgentVMError("Choose a product and how many versions to keep.") }
        let candidates = group.candidates(keeping: count).filter { $0.id != protecting }
        let current = try storage()
        guard current == preview else { throw AgentVMError("Storage changed. Review the new preview.") }
        let lock = try VMFileLock(at: storageLock, wait: true)
        defer { lock.release() }
        var policy = try readPolicy()
        let references = try protectedItems()
        guard policy == preview.policy else { throw AgentVMError("Retention settings changed. Review the preview.") }
        for candidate in candidates {
            guard let offer = candidate.offer, !policy.pinned.contains(candidate.id),
                !references.contains(where: { $0.reason(for: candidate.item) != nil }),
                try !isInUse(candidate.item), try Identity(candidate.file) == candidate.identity,
                try library.read(GuestCodexOffer.self, from: receiptFile(candidate.id)) == offer
            else { throw AgentVMError("The installer is protected or changed. Review the preview again.") }
        }
        for candidate in candidates {
            let marker = retirementFile(candidate.id)
            try Data().write(to: marker, options: .withoutOverwriting)
            do {
                try FileManager.default.removeItem(at: candidate.file)
            } catch {
                try? FileManager.default.removeItem(at: marker)
                throw error
            }
            try? FileManager.default.removeItem(at: receiptFile(candidate.id))
        }
        if automatic {
            policy.keep[product] = count
            try library.write(policy, to: policyFile)
        }
    }

    func keepAll(_ product: String) throws {
        try prepareManagedState()
        let lock = try VMFileLock(at: storageLock, wait: true)
        defer { lock.release() }
        var policy = try readPolicy()
        policy.keep[product] = nil
        try library.write(policy, to: policyFile)
    }

    func applyAutomaticRetention(for item: GuestInstallerItem) throws {
        guard try readPolicy().keep[item.product] != nil else { return }
        let preview = try storage()
        guard let count = preview.policy.keep[item.product] else { return }
        try applyRetention(
            preview: preview, product: item.product, keeping: count, automatic: false, protecting: item.id)
    }
}
