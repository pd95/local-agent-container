import AppKit
import Darwin
import Foundation

@MainActor
final class GuestOpenAIService {
    private var connection: Connection?
    private(set) var changingDesktopDefault = false

    var starting: Bool { connection.map { !$0.stopped && !$0.ready && $0.grant.foregroundModel == nil } ?? false }
    var ready: Bool { connection.map { !$0.stopped && $0.ready && $0.grant.foregroundModel == nil } ?? false }
    var hasDesktopDefault: Bool { GuestOpenAIDesktop.hasReceipt }
    var desktopDefaultWarning: String? { connection?.desktopDefaultWarning }

    func openShell() {
        guard ready, let shell = connection?.shell else { return }
        NSWorkspace.shared.open(shell)
    }

    func stop() { connection?.stop() }

    func useAsDesktopDefault() async throws -> GuestOpenAIDesktop.Outcome {
        guard ready, let route = connection?.desktopRoute else {
            throw GuestDeveloperToolsError("Start the ChatGPT connection before changing the Codex default.")
        }
        return try await changeDesktopDefault(.enable(route))
    }

    func restoreDesktopDefault(replaceLaterEdits: Bool) async throws -> GuestOpenAIDesktop.Outcome {
        try await changeDesktopDefault(.restore(replaceLaterEdits: replaceLaterEdits))
    }

    private func changeDesktopDefault(
        _ operation: GuestOpenAIDesktop.Operation
    ) async throws -> GuestOpenAIDesktop.Outcome {
        guard !changingDesktopDefault, !starting else {
            throw GuestDeveloperToolsError("Wait for the current Codex change to finish and try again.")
        }
        changingDesktopDefault = true
        defer { changingDesktopDefault = false }
        let outcome = try await GuestOpenAIDesktop.run(operation, using: GuestOpenAIProfile())
        connection?.desktopDefaultWarning = nil
        return outcome
    }

    func serve(_ grant: GuestOpenAIRoute.SharedGrant, on descriptor: Int32) async {
        if connection?.retired == true { connection = nil }
        guard connection == nil, let owner = GuestSocketIO.EndMonitor(socket: descriptor), !owner.isClosed else {
            await respond(.failed("AgentVM-Guest already has a Codex connection."), on: descriptor)
            return
        }
        let current = Connection(grant: grant, descriptor: descriptor, owner: owner)
        connection = current
        let startup = Task { try await current.start() }
        current.startup = startup
        let watchOwner = Task {
            while !owner.isClosed {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
            current.stop()
        }
        switch await startup.result {
        case .success where !current.stopped && !owner.isClosed:
            await respond(current.activation, on: descriptor)
            await GuestSocketIO.perform { _ = GuestSocketIO.read(count: 1, on: descriptor) { !owner.isClosed } }
        case .failure(let error) where !owner.isClosed && !current.stopped:
            await respond(.failed(error.localizedDescription), on: descriptor)
        default:
            break
        }
        watchOwner.cancel()
        current.stop()
        await current.waitForExit()
        if current.retired, connection === current { connection = nil }
    }

    private func respond(_ response: GuestOpenAIRoute.SharedReply, on descriptor: Int32) async {
        await GuestSocketIO.perform {
            _ = GuestSocketIO.writeMessage(response, on: descriptor, deadline: .now + .seconds(2))
        }
    }

    @MainActor
    private final class Connection {
        let grant: GuestOpenAIRoute.SharedGrant
        let descriptor: Int32
        let owner: GuestSocketIO.EndMonitor
        var startup: Task<Void, any Error>?
        private var server: Process?
        private var relay: GuestOpenAILoopback?
        private var auth: GuestOpenAIAuth?
        private var scratch: URL?
        private(set) var shell: URL?
        private(set) var desktopRoute: GuestOpenAIDesktop.Route?
        private(set) var activation = GuestOpenAIRoute.SharedReply.ready
        var desktopDefaultWarning: String?
        private(set) var ready = false
        private(set) var stopped = false
        private var cleanupFinished = false
        var retired: Bool { cleanupFinished && (server?.isRunning != true) }

        init(grant: GuestOpenAIRoute.SharedGrant, descriptor: Int32, owner: GuestSocketIO.EndMonitor) {
            self.grant = grant
            self.descriptor = descriptor
            self.owner = owner
        }

        func start() async throws {
            try checkOwner()
            let profile = try GuestOpenAIProfile()
            let control = profile.socket
            let foreground = grant.foregroundModel != nil
            guard foreground || Self.controlPeer(control) == .absent else {
                throw GuestDeveloperToolsError("Stop this profile’s existing Codex App Server and try again.")
            }
            let folder = try Self.temporaryDirectory()
            scratch = folder
            let relay = try GuestOpenAILoopback(capability: grant.capability)
            self.relay = relay
            let base = "http://127.0.0.1:\(relay.port)/v1"
            let catalog = try await GuestOpenAICodex.fetchCatalog(
                baseURL: base, capability: grant.capability, model: grant.foregroundModel)
            try checkOwner()
            let credentialSocket = folder.appending(path: "auth").path
            auth = try GuestOpenAIAuth(path: credentialSocket, grant: grant, owner: owner)
            let authArguments = [
                GuestOpenAIRoute.authArgument, credentialSocket, grant.registration.uuidString,
                grant.instance.uuidString,
            ]
            let settings = try profile.configure(
                baseURL: base, catalog: catalog.data, model: catalog.model, registration: grant.registration,
                authArguments: authArguments, foregroundDirectory: foreground ? folder : nil)
            try checkOwner()
            if foreground {
                let manifest = folder.appending(path: GuestOpenAIProfile.foregroundManifestName)
                try JSONEncoder().encode(settings).write(to: manifest, options: .withoutOverwriting)
                activation = .foregroundReady(manifest.path)
                ready = true
                return
            }
            let server = profile.server(settings: settings)
            server.terminationHandler = { [weak self] _ in
                Task { @MainActor in
                    if self?.ready == true { self?.stop() }
                }
            }
            try server.run()
            self.server = server
            let deadline = ContinuousClock.now + .seconds(8)
            while Self.controlPeer(control) != .active(server.processIdentifier) {
                try checkOwner()
                guard server.isRunning, .now < deadline else {
                    throw GuestDeveloperToolsError(
                        "Codex did not open its own App Server socket. Check for an existing server in this profile.")
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            try checkOwner()
            guard server.isRunning else { throw GuestDeveloperToolsError("Codex App Server stopped during startup.") }
            let route = GuestOpenAIDesktop.Route(
                registration: grant.registration, baseURL: base, catalog: catalog.data, model: catalog.model,
                authArguments: authArguments)
            if GuestOpenAIDesktop.hasReceipt {
                do { _ = try await GuestOpenAIDesktop.run(.refresh(route), using: profile) } catch {
                    try checkOwner()
                    desktopDefaultWarning = error.localizedDescription
                }
            }
            try checkOwner()
            guard server.isRunning else { throw GuestDeveloperToolsError("Codex App Server stopped during startup.") }
            desktopRoute = route
            shell = try Self.makeShell(in: folder)
            ready = true
        }

        func stop() {
            guard !stopped else { return }
            stopped = true
            GuestExecWire.stop(descriptor)
            startup?.cancel()
            startup = nil
            auth?.stop()
            relay?.stop()
            if let server, server.isRunning { server.terminate() }
            if let scratch { try? FileManager.default.removeItem(at: scratch) }
        }

        func waitForExit() async {
            defer { cleanupFinished = true }
            guard let server else { return }
            await wait(for: server, until: .now + .seconds(2))
            if server.isRunning {
                _ = kill(server.processIdentifier, SIGKILL)
                await wait(for: server, until: .now + .seconds(2))
            }
        }

        private func wait(for process: Process, until deadline: ContinuousClock.Instant) async {
            while process.isRunning, .now < deadline {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            }
        }

        private func checkOwner() throws {
            try Task.checkCancellation()
            if stopped || owner.isClosed { throw CancellationError() }
        }

        private static func temporaryDirectory() throws -> URL {
            var template = Array("/private/tmp/agentvm-chatgpt.XXXXXXXX".utf8CString)
            guard mkdtemp(&template) != nil else {
                throw GuestDeveloperToolsError("Could not create the private guest Codex directory.")
            }
            return URL(filePath: String(decoding: template.dropLast().map { UInt8(bitPattern: $0) }, as: UTF8.self))
        }

        private enum ControlPeer: Equatable {
            case absent
            case active(pid_t)
            case unverified
        }

        private static func controlPeer(_ control: URL) -> ControlPeer {
            let path = control.resolvingSymlinksInPath().path
            var entry = stat()
            guard lstat(path, &entry) == 0 else { return errno == ENOENT ? .absent : .unverified }
            guard GuestOpenAIAuth.privateSocket(path) else { return .unverified }
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return .unverified }
            defer { close(fd) }
            guard GuestOpenAIRoute.configure(fd) else { return .unverified }
            let status = GuestOpenAIAuth.connectionStatus(fd, path: path, deadline: .now + .milliseconds(50))
            if status == ECONNREFUSED || status == ENOENT { return .absent }
            guard status == 0, GuestOpenAIAuth.sameUser(fd) else { return .unverified }
            var peer: pid_t = 0
            var size = socklen_t(MemoryLayout<pid_t>.size)
            guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peer, &size) == 0 else { return .unverified }
            return .active(peer)
        }

        private static func makeShell(in folder: URL) throws -> URL {
            let script = """
                #!/bin/sh
                export CODEX_HOME="$HOME/.codex"
                export PATH="$HOME/.local/bin:$PATH"
                export NO_PROXY="${NO_PROXY:+$NO_PROXY,}127.0.0.1,localhost,::1"
                export no_proxy="${no_proxy:+$no_proxy,}127.0.0.1,localhost,::1"
                unset OPENAI_API_KEY CODEX_API_KEY CODEX_ACCESS_TOKEN
                printf '%s\\n' 'Use codex --profile \(GuestOpenAIRoute.profileName) for ChatGPT on the Mac.'
                cd "$HOME" || exit
                exec "${SHELL:-/bin/zsh}" -i

                """
            let shell = folder.appending(path: "AgentVM Codex.command")
            try Data(script.utf8).write(to: shell, options: .withoutOverwriting)
            guard chmod(shell.path, 0o700) == 0 else {
                throw GuestDeveloperToolsError("Could not prepare the Codex shell.")
            }
            return shell
        }
    }
}
