import Darwin
import Dispatch
import Foundation
import Synchronization

struct GuestExecRequest: Sendable {
    let arguments: [String]
    let terminal: Bool

    init(_ options: ArraySlice<String>) throws {
        var remaining = options
        terminal = remaining.first == "--tty"
        if terminal { _ = remaining.popFirst() }
        if remaining.isEmpty && terminal {
            arguments = []
            return
        }
        guard remaining.popFirst() == "--", let first = remaining.first, !first.isEmpty else {
            throw AgentVMError("Use exec --name NAME [--tty] -- COMMAND [ARGUMENT ...], or exec --name NAME --tty.")
        }
        arguments = Array(remaining)
    }
}

enum VMGuestCommandClient {
    final class RouteLifetime: Sendable {
        private let socket: Mutex<Int32?>
        private let monitor: GuestSocketIO.EndMonitor

        init?(descriptor: Int32) {
            guard let monitor = GuestSocketIO.EndMonitor(socket: descriptor) else { return nil }
            self.monitor = monitor
            socket = Mutex(descriptor)
        }

        var isClosed: Bool { socket.withLock { $0 == nil } || monitor.isClosed }

        func sharedReply() async -> GuestOpenAIRoute.SharedReply? {
            let reader = socket.withLock { $0.map { fcntl($0, F_DUPFD_CLOEXEC, 3) } ?? -1 }
            guard reader >= 0 else { return nil }
            return await withTaskCancellationHandler {
                await GuestSocketIO.perform {
                    defer { close(reader) }
                    return GuestSocketIO.readMessage(
                        GuestOpenAIRoute.SharedReply.self, on: reader, deadline: .now + .seconds(32))
                }
            } onCancel: {
                revoke()
            }
        }

        func revoke() {
            socket.withLock { fd in
                guard let descriptor = fd else { return }
                fd = nil
                GuestExecWire.stop(descriptor)
                close(descriptor)
            }
        }

        deinit { revoke() }
    }

    static func wait(for runtime: VMRuntime, boot: VMBoot, seconds: Int) async throws {
        let path = try socket(from: boot)
        let deadline = ContinuousClock.now + .seconds(seconds)
        let identity = selection(runtime, boot: boot)
        while .now < deadline {
            guard let current = runtime.status(), current.id == boot.id, current.shutdown == nil else {
                throw AgentVMError("The selected VM stopped or restarted while waiting for Guest.")
            }
            if let failure = current.startupUpdateFailure { throw AgentVMError(failure) }
            switch current.guestCommandReadiness {
            case .unsupported:
                throw failure(.unsupported, vm: runtime.record.name)
            case .revoked:
                throw failure(.revoked, vm: runtime.record.name)
            case .ready:
                let probe = await GuestSocketIO.perform {
                    Result {
                        let (descriptor, reply) = try VMGuestCommandLocal.connect(
                            path: path, selecting: identity, deadline: min(deadline, .now + .seconds(12)))
                        close(descriptor)
                        return reply
                    }
                }
                guard let current = runtime.status(), current.id == boot.id, current.shutdown == nil else {
                    throw AgentVMError("The selected VM stopped or restarted while waiting for Guest.")
                }
                let reply: VMGuestCommandLocal.Reply
                do {
                    reply = try probe.get()
                } catch VMGuestCommandLocal.ConnectionFailure.unanswered {
                    break
                }
                switch reply {
                case .ready: return
                case .waiting, .busy: break
                case let rejected: throw failure(rejected, vm: runtime.record.name)
                }
            case .waiting, nil:
                break
            }
            try await Task.sleep(until: min(deadline, .now + .milliseconds(200)), clock: .continuous)
        }
        guard let current = runtime.status(), current.id == boot.id, current.shutdown == nil else {
            throw AgentVMError("The selected VM stopped or restarted while waiting for Guest.")
        }
        throw AgentVMError(
            "Timed out waiting for AgentVM-Guest. The VM is still running. Open its console to sign in or open Guest.")
    }

    static func run(
        _ request: GuestExecRequest, in runtime: VMRuntime, boot: VMBoot, route: RouteLifetime? = nil
    ) async throws -> Int32 {
        let path = try socket(from: boot)
        let selected = selection(runtime, boot: boot)
        let name = runtime.record.name
        let operation: @Sendable () -> Result<Int32, any Error> = {
            Result {
                guard route?.isClosed != true else { throw AgentVMError("The VM’s offline OpenAI route ended.") }
                if request.terminal {
                    guard isatty(STDIN_FILENO) == 1, isatty(STDOUT_FILENO) == 1,
                        tcgetpgrp(STDIN_FILENO) == getpgrp()
                    else { throw AgentVMError("--tty requires a foreground terminal on the Mac.") }
                }
                let terminal = request.terminal ? try VMGuestCommandIO.terminalSize() : nil
                let type = request.terminal ? (ProcessInfo.processInfo.environment["TERM"] ?? "xterm") : nil
                let command = GuestExecWire.Command(
                    arguments: request.arguments, terminal: terminal, terminalType: type)
                guard command.isValid else { throw AgentVMError("Invalid guest command or terminal settings.") }
                let (descriptor, reply) = try VMGuestCommandLocal.connect(
                    path: path, selecting: selected, deadline: .now + .seconds(12))
                defer { close(descriptor) }
                guard reply == .ready else { throw failure(reply, vm: name) }
                guard route?.isClosed != true,
                    GuestSocketIO.writeMessage(
                        command, on: descriptor, deadline: .now + .seconds(2), limit: GuestExecWire.chunkSize)
                else { throw AgentVMError("Could not send the command. Check its argument size and Guest connection.") }
                return try VMGuestCommandIO(descriptor: descriptor).run(terminal: terminal, route: route)
            }
        }
        let result = await withTaskCancellationHandler {
            await GuestSocketIO.perform(operation)
        } onCancel: {
            route?.revoke()
        }
        return try result.get()
    }

    static func readSharedFile(
        _ path: String, in runtime: VMRuntime, boot: VMBoot, deadline: ContinuousClock.Instant
    ) async throws -> Data? {
        let socketPath = try socket(from: boot)
        let selected = selection(runtime, boot: boot)
        let name = runtime.record.name
        return try await GuestSocketIO.perform {
            Result {
                let (descriptor, reply) = try VMGuestCommandLocal.connect(
                    path: socketPath, selecting: selected, deadline: deadline)
                defer { close(descriptor) }
                guard reply == .ready else { throw failure(reply, vm: name) }
                let command = GuestExecWire.Command(arguments: ["/bin/cat", path], terminal: nil, terminalType: nil)
                guard command.isValid,
                    GuestSocketIO.writeMessage(
                        command, on: descriptor, deadline: deadline, limit: GuestExecWire.chunkSize)
                else { throw AgentVMError("Could not ask Guest to read the selected file.") }
                let open = { ContinuousClock.now < deadline }
                try GuestExecWire.send(.inputEnd, to: descriptor, isOpen: open)
                var data = Data()
                while open() {
                    let (kind, bytes) = try GuestExecWire.receive(from: descriptor, isOpen: open)
                    switch kind {
                    case .output:
                        guard data.count + bytes.count <= VMShareVerification.limit else {
                            throw AgentVMError("The Guest file exceeds the 16 MiB comparison limit.")
                        }
                        data.append(contentsOf: bytes)
                    case .errorOutput: continue
                    case .exit where bytes.count == 1: return bytes[0] == 0 ? data : nil
                    default: throw AgentVMError("Could not finish the Guest file check. Check the connection.")
                    }
                }
                throw AgentVMError("The Guest read timed out. Check the connection and try again.")
            }
        }.get()
    }

    private static func socket(from boot: VMBoot) throws -> String {
        guard boot.shutdown == nil else { throw AgentVMError("The selected VM is shutting down.") }
        if boot.guestCommandReadiness == .revoked { throw AgentVMError(VMGuestCommandReadiness.recovery) }
        guard let path = boot.guestCommandSocket else {
            throw AgentVMError(
                boot.startupWarning ?? "Guest commands are disabled for this run. Restart with --allow-exec.")
        }
        return path
    }

    private static func selection(_ runtime: VMRuntime, boot: VMBoot) -> VMGuestCommandLocal.Selection {
        .init(version: GuestExecWire.version, vm: runtime.record.id, boot: boot.id)
    }

    private static func failure(_ reply: VMGuestCommandLocal.Reply, vm: String) -> AgentVMError {
        switch reply {
        case .unsupported:
            AgentVMError("Update AgentVM-Guest from AgentVM Setup in the selected VM.")
        case .revoked:
            AgentVMError(VMGuestCommandReadiness.recovery)
        case .relayUnavailable:
            AgentVMError("The selected VM cannot start a relay right now.")
        case .wrongVM:
            AgentVMError("The runner does not match the selected VM and boot.")
        case .busy:
            AgentVMError("The selected VM is busy serving guest commands.")
        case .ready, .waiting:
            AgentVMError("AgentVM-Guest is unavailable in “\(vm)”. Open its console, sign in, and open AgentVM-Guest.")
        }
    }
}

private final class VMGuestCommandIO: @unchecked Sendable {
    private let descriptor: Int32
    private let terminalLock = NSLock()
    private var savedTerminal: termios?
    private var interrupted = false
    private var streamEnded = false
    private var exitSignal: Int32?

    init(descriptor: Int32) { self.descriptor = descriptor }

    static func terminalSize() throws -> GuestExecWire.TerminalSize {
        var size = winsize()
        guard ioctl(STDIN_FILENO, TIOCGWINSZ, &size) == 0 else {
            throw AgentVMError("Could not read the Mac terminal size.")
        }
        return GuestExecWire.TerminalSize(size)
    }

    func run(terminal: GuestExecWire.TerminalSize?, route: VMGuestCommandClient.RouteLifetime?) throws -> Int32 {
        _ = signal(SIGPIPE, SIG_IGN)
        let signals = [SIGINT, SIGTERM, SIGHUP, SIGQUIT, SIGTSTP].map { number in
            watch(number) { [self] in
                terminalLock.withLock { exitSignal = number }
                restoreTerminal(interrupted: true)
                GuestExecWire.stop(descriptor)
                if let route { route.revoke() } else { exit(128 + number) }
            }
        }
        defer {
            restoreTerminal()
            for source in signals { source.cancel() }
        }
        if terminal != nil { try enterRawMode() }

        let inputTask = DispatchGroup()
        inputTask.enter()
        Thread.detachNewThread { [self] in
            defer { inputTask.leave() }
            do {
                try pumpInput(terminal: terminal)
            } catch {
                GuestExecWire.stop(descriptor)
            }
        }
        defer {
            terminalLock.withLock { streamEnded = true }
            restoreTerminal()
            GuestExecWire.stop(descriptor)
            inputTask.wait()
        }
        do {
            while true {
                let (kind, bytes) = try GuestExecWire.receive(from: descriptor) { route?.isClosed != true }
                switch kind {
                case .output: try writeOutput(bytes, to: STDOUT_FILENO, route: route)
                case .errorOutput: try writeOutput(bytes, to: STDERR_FILENO, route: route)
                case .exit where bytes.count == 1: return Int32(bytes[0])
                case .failure: throw AgentVMError(String(decoding: bytes, as: UTF8.self))
                default: throw AgentVMError("Received an invalid guest command reply.")
                }
            }
        } catch {
            if let number = terminalLock.withLock({ exitSignal }) { return 128 + number }
            if route?.isClosed == true { throw AgentVMError("The VM’s offline OpenAI route ended.") }
            throw error
        }
    }

    private func writeOutput(_ bytes: [UInt8], to fd: Int32, route: VMGuestCommandClient.RouteLifetime?) throws {
        guard let route else { return try GuestExecWire.writeAll(bytes, to: fd) }
        var offset = 0
        var event = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        while offset < bytes.count {
            guard !route.isClosed, terminalLock.withLock({ exitSignal == nil }) else { throw CancellationError() }
            let ready = poll(&event, 1, 100)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            guard ready > 0, event.revents & Int16(POLLOUT) != 0 else {
                throw GuestExecWire.Failure("The Mac output stream disconnected.")
            }
            let count = bytes.withUnsafeBytes { buffer in
                Darwin.write(fd, buffer.baseAddress?.advanced(by: offset), min(Int(PIPE_BUF), buffer.count - offset))
            }
            if count < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) { continue }
            guard count > 0 else { throw GuestExecWire.Failure("Could not write Codex output.") }
            offset += count
        }
    }

    private func watch(_ number: Int32, action: @escaping @Sendable () -> Void) -> any DispatchSourceSignal {
        _ = signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
        source.setEventHandler(handler: action)
        source.resume()
        return source
    }

    private func enterRawMode() throws {
        try terminalLock.withLock {
            guard !interrupted else { throw CancellationError() }
            var original = termios()
            guard tcgetattr(STDIN_FILENO, &original) == 0 else {
                throw AgentVMError("Could not read the Mac terminal settings.")
            }
            var raw = original
            cfmakeraw(&raw)
            guard tcsetattr(STDIN_FILENO, TCSANOW, &raw) == 0 else {
                throw AgentVMError("Could not set the Mac terminal to raw mode.")
            }
            savedTerminal = original
        }
    }

    private func restoreTerminal(interrupted: Bool = false) {
        terminalLock.withLock {
            self.interrupted = self.interrupted || interrupted
            guard var original = savedTerminal else { return }
            while tcsetattr(STDIN_FILENO, TCSANOW, &original) < 0 && errno == EINTR {}
            savedTerminal = nil
        }
    }

    private func pumpInput(terminal: GuestExecWire.TerminalSize?) throws {
        var size = terminal
        let isOpen = { [self] in terminalLock.withLock { !streamEnded } }
        var descriptors = [
            pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0),
            pollfd(fd: descriptor, events: 0, revents: 0),
        ]
        while isOpen() {
            let count = poll(&descriptors, 2, 100)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0, descriptors[1].revents == 0 else { return }
            if let previous = size, let current = try? Self.terminalSize(), previous != current {
                size = current
                let encoded = try JSONEncoder().encode(current)
                guard (try? GuestExecWire.send(.resize, Array(encoded), to: descriptor, isOpen: isOpen)) != nil
                else { return }
            }
            if count == 0 { continue }
            let bytes = try GuestExecWire.readChunk(from: STDIN_FILENO)
            if bytes.isEmpty {
                try? GuestExecWire.send(.inputEnd, to: descriptor, isOpen: isOpen)
                return
            }
            guard (try? GuestExecWire.send(.input, bytes, to: descriptor, isOpen: isOpen)) != nil else { return }
        }
    }
}
