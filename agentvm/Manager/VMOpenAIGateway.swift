import Darwin
import Foundation

@MainActor
final class VMOpenAIGateway {
    private let invocation: VMChatGPTCommand.Invocation
    private let folder: URL
    private let apiPath: String
    private let input = Pipe()
    private let process = Process()
    private var listener: (any DispatchSourceRead)?
    private var requests: [Int32: Task<Void, Never>] = [:]
    private var stopped = false
    let grant: GuestOpenAIRoute.Grant
    var isRunning: Bool { process.isRunning }

    init(invocation: VMChatGPTCommand.Invocation) throws {
        self.invocation = invocation
        var template = Array("/private/tmp/agentvm-route.XXXXXXXX".utf8CString)
        guard mkdtemp(&template) != nil else {
            throw AgentVMError("Could not create the private Codex route directory.")
        }
        let base = String(decoding: template.dropLast().map { UInt8(bitPattern: $0) }, as: UTF8.self)
        folder = URL(filePath: base)
        apiPath = base + "/api"
        grant = .init(capability: UUID(), socket: base + "/web")
    }

    func start() async throws {
        guard let script = Bundle.main.url(forResource: "VMOpenAIGateway", withExtension: "mjs") else {
            throw AgentVMError("The AgentVM build is missing its Codex gateway.")
        }
        try listen()
        let catalog = folder.appending(path: "models.json")
        try invocation.catalog.write(to: catalog, options: .withoutOverwriting)
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.arguments = ["node", script.path, grant.socket, apiPath, catalog.path]
        let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
        process.environment = ["PATH": path + ":/opt/homebrew/bin:/usr/local/bin"]
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let writer = input.fileHandleForWriting
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw Self.startFailure }
        try process.run()
        do {
            try writer.write(contentsOf: Data((grant.capability.uuidString + "\n").utf8))
        } catch { throw Self.startFailure }
        let deadline = ContinuousClock.now + .seconds(5)
        while !VMOpenAIRouteSocket.isPrivateWebSocket(grant.socket) {
            guard process.isRunning, .now < deadline else { throw Self.startFailure }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private static var startFailure: AgentVMError {
        AgentVMError("Could not start the Codex gateway. Install Node.js 18.3 or later on the Mac.")
    }

    func stop() async {
        guard !stopped else { return }
        stopped = true
        listener?.cancel()
        listener = nil
        try? input.fileHandleForWriting.close()
        let pending = requests
        for (fd, task) in pending {
            GuestExecWire.stop(fd)
            task.cancel()
        }
        for task in pending.values { await task.value }
        if process.isRunning { process.terminate() }
        try? FileManager.default.removeItem(at: folder)
    }

    private func listen() throws {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw AgentVMError("Could not create the private ChatGPT request socket.") }
        var keep = false
        defer { if !keep { close(fd) } }
        guard GuestOpenAIRoute.configure(fd),
            try VMGuestCommandLocal.withAddress(apiPath, { bind(fd, $0, $1) }) == 0,
            chmod(apiPath, 0o600) == 0, Darwin.listen(fd, 4) == 0
        else { throw AgentVMError("Could not publish the private ChatGPT request socket.") }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setCancelHandler { close(fd) }
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.accept(fd) }
        }
        listener = source
        keep = true
        source.resume()
    }

    private func accept(_ listener: Int32) {
        let fd = Darwin.accept(listener, nil, nil)
        guard fd >= 0 else { return }
        var peer: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        guard !stopped, requests.count < 4, GuestOpenAIRoute.configure(fd),
            getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peer, &size) == 0, peer == process.processIdentifier
        else {
            close(fd)
            return
        }
        requests[fd] = Task {
            defer {
                requests.removeValue(forKey: fd)
                close(fd)
            }
            await serve(fd)
        }
    }

    private func serve(_ fd: Int32) async {
        guard let body = await GuestSocketIO.perform({ GuestOpenAIRoute.readBody(on: fd, until: .now + .seconds(15)) }),
            let endpoint = GuestSocketIO.EndMonitor(socket: fd), !Task.isCancelled
        else { return }
        let disconnect = Task {
            while !endpoint.isClosed {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
            requests[fd]?.cancel()
        }
        defer { disconnect.cancel() }
        do {
            let (bytes, response) = try await invocation.responses(body)
            let type = response.value(forHTTPHeaderField: "Content-Type")?.split(separator: ";", maxSplits: 1)
                .first?.trimmingCharacters(in: .whitespaces).lowercased()
            let requestID = Self.safe(response.value(forHTTPHeaderField: "X-Request-ID"))
            guard response.statusCode == 200, type == nil || type == "text/event-stream" else {
                let status = (400..<600).contains(response.statusCode) ? response.statusCode : 502
                let fields = type == "application/json" ? try await Self.errorFields(bytes) : [:]
                let diagnosis = response.statusCode == 200 ? "unexpected_upstream_media_type" : nil
                let code = fields["code"] ?? diagnosis ?? "upstream_http_\(response.statusCode)"
                _ = await reply(
                    .init(status: status, code: code, param: fields["param"], requestID: requestID), to: fd)
                return
            }
            guard await reply(.init(status: 200, requestID: requestID), to: fd) else { return }
            try await stream(bytes, to: fd, whileOpen: { !endpoint.isClosed })
        } catch let failure as VMChatGPTHTTP.Failure {
            _ = await reply(.init(status: failure.status ?? 502, code: failure.code), to: fd)
        } catch {
            // Closing the socket also ends an SSE response that already started.
        }
    }

    private func reply(_ value: GuestOpenAIRoute.Reply, to fd: Int32) async -> Bool {
        await GuestSocketIO.perform { GuestSocketIO.writeMessage(value, on: fd, deadline: .now + .seconds(3)) }
    }

    private func stream(_ bytes: URLSession.AsyncBytes, to fd: Int32, whileOpen: @escaping @Sendable () -> Bool)
        async throws
    {
        var buffer: [UInt8] = []
        for try await byte in bytes {
            buffer.append(byte)
            if byte == 10 || buffer.count >= 8192 {
                let chunk = buffer
                guard await GuestSocketIO.perform({ GuestSocketIO.write(chunk, on: fd, whileOpen: whileOpen) })
                else { return }
                buffer.removeAll(keepingCapacity: true)
            }
        }
        let tail = buffer
        if !tail.isEmpty {
            _ = await GuestSocketIO.perform { GuestSocketIO.write(tail, on: fd, whileOpen: whileOpen) }
        }
    }

    private static func errorFields(_ bytes: URLSession.AsyncBytes) async throws -> [String: String] {
        var data = Data()
        for try await byte in bytes {
            guard data.count < 16 * 1024 else { return [:] }
            data.append(byte)
        }
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let error = object?["error"] as? [String: Any]
        var result: [String: String] = [:]
        for key in ["code", "param"] { result[key] = safe(error?[key] as? String) }
        return result
    }

    private static func safe(_ value: String?) -> String? {
        guard let value, value.range(of: #"\A[A-Za-z0-9_.\[\]-]{1,160}\z"#, options: .regularExpression) != nil
        else { return nil }
        return value
    }
}
