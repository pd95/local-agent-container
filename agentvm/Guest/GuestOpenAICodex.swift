import Darwin
import Dispatch
import Foundation
import Synchronization

enum GuestOpenAICodex {
    static func run(_ args: [String]) async -> Int32 {
        do { return try await launch(args) } catch {
            FileHandle.standardError.write(Data("AgentVM-Guest: \(error.localizedDescription)\n".utf8))
            return EXIT_FAILURE
        }
    }

    private static func launch(_ args: [String]) async throws -> Int32 {
        guard args.count >= 3, let capability = UUID(uuidString: args[0]),
            args[1].range(of: #"\A[A-Za-z0-9_.-]{1,160}\z"#, options: .regularExpression) != nil,
            let registration = UUID(uuidString: args[2])
        else { throw GuestDeveloperToolsError("Invalid offline Codex invocation.") }
        let arguments = args.dropFirst(3)
        let options = arguments.prefix { $0 != "--" }
        guard !options.contains(where: { $0 == "-p" || $0 == "--profile" || $0.hasPrefix("--profile=") }) else {
            throw GuestDeveloperToolsError("The offline OpenAI launcher selects the agentvm-chatgpt profile.")
        }
        let profile = try GuestOpenAIProfile()
        let relay = try GuestOpenAILoopback(capability: capability)
        defer { relay.stop() }
        let baseURL = "http://127.0.0.1:\(relay.port)/v1"
        let catalog = try await fetchCatalog(baseURL: baseURL, capability: capability, model: args[1])
        _ = try profile.configure(
            baseURL: baseURL, catalog: catalog.data, model: catalog.model, registration: registration,
            authArguments: [GuestOpenAIRoute.authArgument, GuestOpenAIAuth.legacyArgument])
        var environment = profile.environment
        environment["AGENTVM_CODEX_CAPABILITY"] = capability.uuidString
        var launch = [profile.codex.path, "--profile", GuestOpenAIRoute.profileName]
        if !options.contains("--no-daemon") { launch.append("--no-daemon") }
        return try runInForeground(launch + arguments, environment: environment)
    }

    static func fetchCatalog(
        baseURL: String, capability: UUID, model: String? = nil
    ) async throws -> (data: Data, model: String) {
        guard let url = URL(string: baseURL + "/models") else {
            throw GuestDeveloperToolsError("The guest Codex plan route is invalid.")
        }
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.setValue("Bearer \(capability.uuidString)", forHTTPHeaderField: "Authorization")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 5
        // This request carries the relay credential and must stay on guest loopback.
        configuration.connectionProxyDictionary = [
            "HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
            "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0,
        ]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 4 * 1024 * 1024,
            let catalog = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
            let entries = catalog["models"] as? [[String: Any]],
            let selected = entries.compactMap({ $0["slug"] as? String }).first(where: { model == nil || $0 == model }),
            selected.range(of: #"\A[A-Za-z0-9_.-]{1,160}\z"#, options: .regularExpression) != nil
        else { throw GuestDeveloperToolsError("The Mac did not provide the requested Codex model catalog.") }
        return (data, selected)
    }

    private static func runInForeground(_ arguments: [String], environment: [String: String]) throws -> Int32 {
        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else {
            throw GuestDeveloperToolsError("Could not prepare the foreground Codex process.")
        }
        defer { posix_spawnattr_destroy(&attributes) }
        let signals = [SIGINT, SIGTERM, SIGHUP, SIGQUIT]
        var defaults = sigset_t()
        var mask = sigset_t()
        sigemptyset(&defaults)
        sigemptyset(&mask)
        for number in signals {
            sigaddset(&defaults, number)
            // Let the child receive shutdown signals while the relay stays alive long enough to clean up.
            _ = signal(number, SIG_IGN)
        }
        // A Swift worker thread can block SIGCHLD, which Codex needs to observe shell completion.
        sigaddset(&defaults, SIGCHLD)
        let flags = Int16(POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK)
        guard posix_spawnattr_setsigdefault(&attributes, &defaults) == 0,
            posix_spawnattr_setsigmask(&attributes, &mask) == 0,
            posix_spawnattr_setflags(&attributes, flags) == 0
        else { throw GuestDeveloperToolsError("Could not configure Codex signal handling.") }
        var child: pid_t = 0
        let variables = environment.map { "\($0.key)=\($0.value)" }
        let status = try GuestExecProcess.withArguments(variables) { env in
            try GuestExecProcess.withArguments(arguments) { argv in
                posix_spawn(&child, arguments[0], nil, &attributes, argv, env)
            }
        }
        guard status == 0 else { throw GuestDeveloperToolsError("Could not start Codex (errno \(status)).") }
        var result: Int32 = 0
        while waitpid(child, &result, 0) < 0 {
            guard errno == EINTR else { throw GuestDeveloperToolsError("Could not wait for Codex to exit.") }
        }
        let terminatingSignal = result & 0x7f
        return terminatingSignal == 0 ? (result >> 8) & 0xff : 128 + terminatingSignal
    }
}

final class GuestOpenAILoopback: Sendable {
    private struct State {
        var stopped = false
        var bridges: [Int32: Int32] = [:]
    }

    let port: UInt16
    private let capability: UUID
    private let listener: any DispatchSourceRead
    private let state = Mutex(State())

    init(capability: UUID) throws {
        self.capability = capability
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw GuestDeveloperToolsError("Could not open the guest Codex loopback socket.") }
        var keep = false
        defer { if !keep { close(fd) } }
        var address = sockaddr_in()
        let addressSize = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_len = UInt8(addressSize)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = in_addr_t(INADDR_LOOPBACK).bigEndian
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, addressSize) }
        }
        guard bound == 0, GuestOpenAIRoute.configure(fd), Darwin.listen(fd, 4) == 0 else {
            throw GuestDeveloperToolsError("Could not bind the guest Codex loopback socket.")
        }
        var size = addressSize
        let resolved = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) }
        }
        guard resolved == 0 else { throw GuestDeveloperToolsError("Could not identify the guest Codex loopback port.") }
        port = UInt16(bigEndian: address.sin_port)
        listener = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global(qos: .utility))
        listener.setCancelHandler { close(fd) }
        listener.setEventHandler { [weak self] in self?.accept(fd) }
        keep = true
        listener.resume()
    }

    func stop() {
        listener.cancel()
        state.withLock { state in
            state.stopped = true
            for (fd, host) in state.bridges {
                GuestExecWire.stop(fd)
                if host >= 0 { GuestExecWire.stop(host) }
            }
        }
    }

    private func accept(_ listener: Int32) {
        let client = Darwin.accept(listener, nil, nil)
        guard client >= 0 else { return }
        let admitted =
            GuestOpenAIRoute.configure(client)
            && state.withLock { state in
                guard !state.stopped, state.bridges.count < 4 else { return false }
                state.bridges[client] = -1
                return true
            }
        guard admitted else {
            close(client)
            return
        }
        Thread.detachNewThread { self.connect(client) }
    }

    private func connect(_ client: Int32) {
        let host = socket(AF_VSOCK, SOCK_STREAM, 0)
        defer {
            state.withLock { _ = $0.bridges.removeValue(forKey: client) }
            close(client)
            if host >= 0 { close(host) }
        }
        guard host >= 0, GuestOpenAIRoute.configure(host),
            GuestSocketIO.connectToHost(host, port: GuestOpenAIRoute.port, deadline: .now + .seconds(2))
        else { return }
        let admitted = state.withLock { state in
            guard !state.stopped else { return false }
            state.bridges[client] = host
            return true
        }
        guard admitted, GuestSocketIO.writeMessage(capability, on: host, deadline: .now + .seconds(2)) else { return }
        GuestOpenAIRoute.bridge(client, host)
    }
}
