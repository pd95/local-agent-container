import Darwin
import Foundation

extension GuestOpenAIDesktop {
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
                Result {
                    var rpc = RPC(descriptor: descriptor)
                    return try perform(operation, at: location, via: &rpc)
                }
            }
        } onCancel: {
            GuestExecWire.stop(descriptor)
        }
        try Task.checkCancellation()
        return try result.get()
    }

    private struct RPC: ConfigurationAccess {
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
