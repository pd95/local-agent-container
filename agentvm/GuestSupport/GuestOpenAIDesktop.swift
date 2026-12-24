import Darwin
import Foundation

nonisolated struct GuestOpenAIDesktop {
    struct Route: Sendable {
        let registration: UUID
        let baseURL: String
        let catalog: Data
        let model: String
        let authArguments: [String]
    }

    enum Operation: Sendable {
        case enable(Route)
        case refresh(Route)
        case restore(replaceLaterEdits: Bool)
    }

    enum Outcome: Equatable, Sendable {
        case unchanged
        case enabled
        case restored
        case restoreNeedsApproval
    }

    typealias Values = [String: Data]

    // A JSON null represents an absent key.
    private struct Receipt: Codable {
        let registration: UUID
        var before: Values
        var applied: Values
        var pending: Values?
    }

    struct Location: Sendable {
        let config: URL
        let service: URL
        let helper: URL

        var receipt: URL { service.appending(path: GuestOpenAIDesktop.receiptName) }

        func catalog(for registration: UUID) -> URL {
            service.appending(path: "desktop-models-\(registration.uuidString.lowercased()).json")
        }
    }

    private static let receiptName = "desktop-default.json"

    static var hasReceipt: Bool {
        let path = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: GuestOpenAIRoute.serviceDirectory).appending(path: receiptName).path
        var info = stat()
        return lstat(path, &info) == 0
    }

    protocol ConfigurationAccess {
        mutating func readConfiguration(_ file: URL) throws -> Configuration
        mutating func write(_ values: Values, to file: URL, version: String) throws
    }

    static func perform(
        _ operation: Operation, at location: Location, via rpc: inout some ConfigurationAccess
    ) throws -> Outcome {
        let lockPath = location.service.appending(path: "desktop-default.lock").path
        let lock = open(lockPath, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard lock >= 0 else { throw failed }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            throw GuestDeveloperToolsError("A Codex default change is already in progress. Try again.")
        }
        var receipt = try loadReceipt(location.receipt)
        if receipt == nil {
            switch operation {
            case .refresh, .restore: return .unchanged
            case .enable: break
            }
        }
        let configuration = try rpc.readConfiguration(location.config)
        if var initial = receipt, initial.applied == initial.before, let pending = initial.pending {
            let current = try configuration.values(for: initial.before.keys)
            if current == initial.before {
                try FileManager.default.removeItem(at: location.receipt)
                receipt = nil
            } else if current == pending {
                initial.applied = pending
                initial.pending = nil
                try writePrivate(JSONEncoder().encode(initial), at: location.receipt)
                receipt = initial
            } else {
                if case .restore(let replaceLaterEdits) = operation {
                    guard replaceLaterEdits else { return .restoreNeedsApproval }
                } else {
                    throw GuestDeveloperToolsError("Codex provider settings changed. Review them before retrying.")
                }
            }
        }
        switch operation {
        case .enable(let route):
            if let receipt, receipt.registration != route.registration {
                throw GuestDeveloperToolsError("Restore the previous Codex default before choosing another account.")
            }
            try apply(route, previous: receipt, configuration: configuration, at: location, via: &rpc)
            return .enabled
        case .refresh(let route):
            guard let receipt, receipt.registration == route.registration else { return .unchanged }
            try apply(route, previous: receipt, configuration: configuration, at: location, via: &rpc)
            return .unchanged
        case .restore(let replaceLaterEdits):
            guard let receipt else { return .unchanged }
            return try restore(
                receipt, replaceLaterEdits: replaceLaterEdits, configuration: configuration, at: location, via: &rpc)
        }
    }

    private static func apply(
        _ route: Route, previous: Receipt?, configuration: Configuration, at location: Location,
        via rpc: inout some ConfigurationAccess
    ) throws {
        let provider = GuestOpenAIRoute.provider(for: route.registration)
        let providerKey = "model_providers.\(provider)"
        let catalog = location.catalog(for: route.registration)
        let authorization: [String: Any] = ["command": location.helper.path, "args": route.authArguments]
        let providerSettings: [String: Any] = [
            "name": "ChatGPT on the Mac", "base_url": route.baseURL, "wire_api": "responses",
            "supports_websockets": false, "request_max_retries": 0, "stream_max_retries": 0, "auth": authorization,
        ]
        var target: Values = try [
            "model": fragment(route.model),
            "model_provider": fragment(provider),
            "model_catalog_json": fragment(catalog.path),
            "web_search": fragment("disabled"),
            "features.unbounded_connection_retries": fragment(false),
            providerKey: fragment(providerSettings),
        ]
        let current = try configuration.values(for: target.keys)
        var receipt = previous ?? Receipt(registration: route.registration, before: current, applied: current)
        var preserveModel = false
        if previous != nil {
            // Older receipts did not manage web search. Start from the guest's current user setting.
            if receipt.before["web_search"] == nil {
                receipt.before["web_search"] = current["web_search"]
                receipt.applied["web_search"] = current["web_search"]
                receipt.pending?["web_search"] = current["web_search"]
            }
            let managed = target.keys.filter { $0 != "model" }
            if let pending = receipt.pending, managed.allSatisfy({ current[$0] == pending[$0] }) {
                receipt.applied = pending
            } else if !managed.allSatisfy({ current[$0] == receipt.applied[$0] }) {
                throw GuestDeveloperToolsError("Codex provider settings changed. Review them before retrying.")
            }
            preserveModel = current["model"] != receipt.applied["model"]
            if preserveModel { target["model"] = receipt.applied["model"] }
        } else {
            let selected = configuration.effective["model_provider"] as? String
            let userSelected = configuration.user["model_provider"] as? String
            let manualDefault = [selected, userSelected].compactMap { $0 }.contains { $0.hasPrefix("agentvm_chatgpt") }
            guard !manualDefault, current[providerKey] == null,
                (configuration.effective["model_providers"] as? [String: Any])?[provider] == nil
            else {
                throw GuestDeveloperToolsError("Remove the manual ChatGPT relay provider from Codex before continuing.")
            }
        }
        receipt.pending = target
        // Publish recovery data before a native write can apply, including when its response is interrupted.
        try writePrivate(JSONEncoder().encode(receipt), at: location.receipt)
        try writePrivate(route.catalog, at: catalog)
        let edits = target.filter { $0.value != current[$0.key] && !(preserveModel && $0.key == "model") }
        if !edits.isEmpty { try rpc.write(edits, to: location.config, version: configuration.version) }
        receipt.applied = target
        receipt.pending = nil
        try writePrivate(JSONEncoder().encode(receipt), at: location.receipt)
    }

    private static func restore(
        _ receipt: Receipt, replaceLaterEdits: Bool, configuration: Configuration, at location: Location,
        via rpc: inout some ConfigurationAccess
    ) throws -> Outcome {
        let current = try configuration.values(for: receipt.before.keys)
        let edits = receipt.before.filter { current[$0.key] != $0.value }
        let conflict = edits.keys.contains {
            current[$0] != receipt.applied[$0] && current[$0] != receipt.pending?[$0]
        }
        guard replaceLaterEdits || !conflict else { return .restoreNeedsApproval }
        if !edits.isEmpty { try rpc.write(edits, to: location.config, version: configuration.version) }
        try FileManager.default.removeItem(at: location.receipt)
        return .restored
    }

    private static let null = Data("null".utf8)

    private static func fragment(_ value: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys])
    }

    private static func loadReceipt(_ url: URL) throws -> Receipt? {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if descriptor < 0, errno == ENOENT { return nil }
        guard descriptor >= 0 else { throw failed }
        let input = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG,
            info.st_mode & 0o077 == 0, (1...64 * 1024).contains(info.st_size),
            let data = try input.read(upToCount: Int(info.st_size)),
            let receipt = try? JSONDecoder().decode(Receipt.self, from: data)
        else { throw failed }
        let legacyKeys: Set<String> = [
            "model", "model_provider", "model_catalog_json", "features.unbounded_connection_retries",
            "model_providers.\(GuestOpenAIRoute.provider(for: receipt.registration))",
        ]
        let keys = Set(receipt.before.keys)
        guard keys == legacyKeys || keys == legacyKeys.union(["web_search"]), Set(receipt.applied.keys) == keys,
            receipt.pending.map({ Set($0.keys) == keys }) ?? true
        else { throw failed }
        return receipt
    }

    private static func writePrivate(_ data: Data, at url: URL) throws {
        let temporary = url.deletingLastPathComponent().appending(path: ".desktop-\(UUID().uuidString)")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw failed }
        defer { _ = unlink(temporary.path) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try file.write(contentsOf: data)
        try file.synchronize()
        try file.close()
        guard rename(temporary.path, url.path) == 0 else { throw failed }
    }

    static var failed: GuestDeveloperToolsError {
        GuestDeveloperToolsError("Could not update the Codex default. Check that Codex is current and try again.")
    }

    struct Configuration {
        let effective: [String: Any]
        let user: [String: Any]
        let version: String

        func values(for keys: Values.Keys) throws -> Values {
            let fragments = try keys.map { key in
                (key, try fragment(userValue(for: key) ?? NSNull()))
            }
            return Dictionary(uniqueKeysWithValues: fragments)
        }

        private func userValue(for key: String) -> Any? {
            guard let separator = key.firstIndex(of: ".") else { return user[key] }
            let section = String(key[..<separator])
            let entry = String(key[key.index(after: separator)...])
            return (user[section] as? [String: Any])?[entry]
        }
    }
}
