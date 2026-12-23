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

    enum Outcome: Sendable {
        case unchanged
        case enabled
        case restored
        case restoreNeedsApproval
    }

    // The receipt contains JSON fragments for only the keys AgentVM edits. A null represents an absent key.
    private typealias Values = [String: Data]

    private struct Receipt: Codable {
        let registration: UUID
        let before: Values
        var applied: Values
        var pending: Values?
    }

    private struct Location: Sendable {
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

    static func run(_ operation: Operation, using profile: GuestOpenAIProfile) async throws -> Outcome {
        guard let helper = Bundle.main.executableURL else { throw failed }
        let location = Location(
            config: profile.directory.appending(path: "config.toml"), service: profile.serviceDirectory, helper: helper)
        var sockets: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0 else { throw failed }
        let descriptor = sockets[0]
        let child = FileHandle(fileDescriptor: sockets[1], closeOnDealloc: true)
        defer { close(descriptor) }
        guard GuestOpenAIRoute.configure(descriptor), fcntl(sockets[1], F_SETFD, FD_CLOEXEC) == 0 else { throw failed }
        let process = profile.server(transport: "stdio://", cwd: profile.directory)
        process.standardInput = child
        process.standardOutput = child
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        try child.close()
        let result = await withTaskCancellationHandler {
            await GuestSocketIO.perform {
                Result { try perform(operation, at: location, on: descriptor) }
            }
        } onCancel: {
            GuestExecWire.stop(descriptor)
        }
        try Task.checkCancellation()
        return try result.get()
    }

    private static func perform(_ operation: Operation, at location: Location, on descriptor: Int32) throws -> Outcome {
        let lockPath = location.service.appending(path: "desktop-default.lock").path
        let lock = open(lockPath, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard lock >= 0 else { throw failed }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            throw GuestDeveloperToolsError("A Codex default change is already in progress. Try again.")
        }
        let receipt = try loadReceipt(location.receipt)
        var rpc = RPC(descriptor: descriptor)
        switch operation {
        case .enable(let route):
            if let receipt, receipt.registration != route.registration {
                throw GuestDeveloperToolsError("Restore the previous Codex default before choosing another account.")
            }
            try apply(route, previous: receipt, at: location, via: &rpc)
            return .enabled
        case .refresh(let route):
            guard let receipt, receipt.registration == route.registration else { return .unchanged }
            try apply(route, previous: receipt, at: location, via: &rpc)
            return .unchanged
        case .restore(let replaceLaterEdits):
            guard let receipt else { return .unchanged }
            return try restore(receipt, replaceLaterEdits: replaceLaterEdits, at: location, via: &rpc)
        }
    }

    private static func apply(_ route: Route, previous: Receipt?, at location: Location, via rpc: inout RPC) throws {
        let provider = GuestOpenAIProfile.provider(for: route.registration)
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
            "features.unbounded_connection_retries": fragment(false),
            providerKey: fragment(providerSettings),
        ]
        let configuration = try rpc.readConfiguration(location.config)
        let current = try configuration.values(for: target.keys)
        var receipt = previous ?? Receipt(registration: route.registration, before: current, applied: current)
        var preserveModel = false
        if previous != nil {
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
        _ receipt: Receipt, replaceLaterEdits: Bool, at location: Location, via rpc: inout RPC
    ) throws -> Outcome {
        let configuration = try rpc.readConfiguration(location.config)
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
        let keys: Set<String> = [
            "model", "model_provider", "model_catalog_json", "features.unbounded_connection_retries",
            "model_providers.\(GuestOpenAIProfile.provider(for: receipt.registration))",
        ]
        guard Set(receipt.before.keys) == keys, Set(receipt.applied.keys) == keys,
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

    private static var failed: GuestDeveloperToolsError {
        GuestDeveloperToolsError("Could not update the Codex default. Check that Codex is current and try again.")
    }

    private struct Configuration {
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

    private struct RPC {
        let descriptor: Int32
        let deadline = ContinuousClock.now + .seconds(8)
        var pending = Data()

        mutating func readConfiguration(_ file: URL) throws -> Configuration {
            let client = ["clientInfo": ["name": "AgentVM-Guest", "version": "1"]]
            let params: [String: Any] = ["includeLayers": true, "cwd": file.deletingLastPathComponent().path]
            guard call("initialize", id: 1, params: client) != nil, send(["method": "initialized"]),
                let result = call("config/read", id: 2, params: params),
                let effective = result["config"] as? [String: Any], let layers = result["layers"] as? [[String: Any]],
                let layer = layers.first(where: { item in
                    guard let name = item["name"] as? [String: Any] else { return false }
                    return name["type"] as? String == "user" && name["file"] as? String == file.path
                }), let values = layer["config"] as? [String: Any], let version = layer["version"] as? String
            else { throw failed }
            return Configuration(effective: effective, user: values, version: version)
        }

        mutating func write(_ values: Values, to file: URL, version: String) throws {
            let edits: [[String: Any]] = try values.sorted { $0.key < $1.key }.map { key, data in
                let value = try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
                return ["keyPath": key, "value": value, "mergeStrategy": "replace"]
            }
            let params: [String: Any] = ["edits": edits, "expectedVersion": version, "filePath": file.path]
            guard let result = call("config/batchWrite", id: 3, params: params), result["status"] as? String == "ok"
            else {
                throw GuestDeveloperToolsError(
                    "Codex could not safely save the default. Check for config changes and try again.")
            }
        }

        mutating func call(_ method: String, id: Int, params: [String: Any]) -> [String: Any]? {
            guard send(["method": method, "id": id, "params": params]) else { return nil }
            while let line = nextLine() {
                guard let message = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                    message["id"] as? Int == id
                else { continue }
                return message["result"] as? [String: Any]
            }
            return nil
        }

        func send(_ value: [String: Any]) -> Bool {
            guard let bytes = try? JSONSerialization.data(withJSONObject: value) else { return false }
            return GuestSocketIO.write(Array(bytes) + [10], on: descriptor, deadline: deadline)
        }

        mutating func nextLine() -> Data? {
            var buffer = [UInt8](repeating: 0, count: 8192)
            while .now < deadline, pending.count <= 1024 * 1024 {
                if let end = pending.firstIndex(of: 10) {
                    let line = pending.prefix(upTo: end)
                    pending.removeSubrange(...end)
                    return line
                }
                guard GuestSocketIO.ready(descriptor, for: POLLIN, deadline: deadline) else { return nil }
                let count = buffer.withUnsafeMutableBytes { recv(descriptor, $0.baseAddress, $0.count, 0) }
                if count > 0 {
                    pending.append(contentsOf: buffer.prefix(count))
                } else if count == 0 || (errno != EINTR && errno != EAGAIN) {
                    return nil
                }
            }
            return nil
        }
    }
}
