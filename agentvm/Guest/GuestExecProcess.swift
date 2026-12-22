import Darwin
import Dispatch
import Foundation

enum GuestExecProcess {
    static let childArgument = "--guest-exec-child"
    static let workerArgument = "--guest-exec-worker"

    @MainActor
    static func runWorker(_ arguments: ArraySlice<String>) -> Never {
        let peer = STDIN_FILENO
        let lifetime = STDOUT_FILENO
        guard GuestInstall.isInstalled, GuestBoot.consoleUser == geteuid(),
            !lifetimeEnded(lifetime),
            arguments.count == 1, let value = arguments.first, let data = Data(base64Encoded: value),
            let command = try? JSONDecoder().decode(GuestExecWire.Command.self, from: data), command.isValid,
            let executable = Bundle.main.executableURL?.path
        else { exit(126) }
        _ = signal(SIGPIPE, SIG_IGN)
        do {
            try run(command, executable: executable, flow: StreamState(peer: peer, lifetime: lifetime))
            exit(0)
        } catch {
            try? GuestExecWire.send(.failure, Array(error.localizedDescription.utf8), to: peer)
            exit(1)
        }
    }

    private static func lifetimeEnded(_ lifetime: Int32) -> Bool {
        // This socket carries no stream data. A read event is a cancellation byte or EOF.
        var request = pollfd(fd: lifetime, events: Int16(POLLIN), revents: 0)
        let count = poll(&request, 1, 0)
        return count > 0 || (count < 0 && errno != EINTR)
    }

    private static func run(_ command: GuestExecWire.Command, executable: String, flow: StreamState) throws {
        if let size = command.terminal {
            var master: Int32 = -1
            var slave: Int32 = -1
            var window = size.window
            guard openpty(&master, &slave, nil, nil, &window) == 0 else {
                throw GuestExecWire.Failure("Could not allocate the guest terminal.")
            }
            let terminal = FileHandle(fileDescriptor: master, closeOnDealloc: true)
            let childEnd = FileHandle(fileDescriptor: slave, closeOnDealloc: true)
            try configureInput(master)
            let child = try spawn(command, executable: executable, descriptors: [slave, slave, slave])
            try? childEnd.close()
            try stream(child, input: terminal, output: terminal, error: nil, flow: flow)
        } else {
            let input = Pipe()
            let output = Pipe()
            let error = Pipe()
            try configureInput(input.fileHandleForWriting.fileDescriptor)
            let child = try spawn(
                command, executable: executable,
                descriptors: [
                    input.fileHandleForReading.fileDescriptor, output.fileHandleForWriting.fileDescriptor,
                    error.fileHandleForWriting.fileDescriptor,
                ])
            try? input.fileHandleForReading.close()
            try? output.fileHandleForWriting.close()
            try? error.fileHandleForWriting.close()
            try stream(
                child, input: input.fileHandleForWriting, output: output.fileHandleForReading,
                error: error.fileHandleForReading, flow: flow)
        }
    }

    private static func configureInput(_ descriptor: Int32) throws {
        guard fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0 else {
            throw GuestExecWire.Failure("Could not configure guest command input.")
        }
    }

    private static func stream(
        _ child: pid_t, input: FileHandle, output: FileHandle, error: FileHandle?, flow: StreamState
    ) throws {
        let terminal = error == nil
        let connection = flow.peer
        let inputTask = DispatchGroup()
        inputTask.enter()
        Thread.detachNewThread {
            defer { inputTask.leave() }
            do {
                try pumpInput(connection, into: input, terminal: terminal, flow: flow)
            } catch {
                flow.cancel()
            }
        }
        defer {
            flow.finish()
            GuestExecWire.stop(connection)
            inputTask.wait()
        }

        // Serialize complete output frames from stdout and stderr, while keeping both pipes drained.
        let writes = NSLock()
        let outputs = DispatchGroup()
        let pump: @Sendable (FileHandle, GuestExecWire.Kind) -> Void = { handle, kind in
            defer { outputs.leave() }
            do {
                let descriptor = handle.fileDescriptor
                var bytesAfterExit = 0
                while try ready(descriptor, events: POLLIN, flow: flow, output: true) {
                    var buffer = [UInt8](repeating: 0, count: GuestExecWire.chunkSize)
                    let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
                    if count == 0 || (count < 0 && terminal && errno == EIO) { return }
                    if count < 0 {
                        if errno == EINTR || errno == EAGAIN { continue }
                        throw GuestExecWire.Failure("Could not read guest command output.")
                    }
                    if flow.draining {
                        bytesAfterExit += count
                        if bytesAfterExit > 1_048_576 {
                            try writes.withLock {
                                let message = "A guest process kept writing after the command exited."
                                try GuestExecWire.send(.failure, Array(message.utf8), to: connection) { flow.open }
                            }
                            throw GuestExecWire.Failure("The guest command output did not close.")
                        }
                    }
                    try writes.withLock {
                        try GuestExecWire.send(kind, Array(buffer.prefix(count)), to: connection) { flow.open }
                    }
                }
            } catch {
                flow.cancel()
            }
        }
        if let error {
            outputs.enter()
            Thread.detachNewThread { pump(error, .errorOutput) }
        }
        outputs.enter()
        Thread.detachNewThread { pump(output, .output) }
        observeExit(child, flow: flow)
        flow.beginDrain()
        outputs.wait()

        let status = reap(
            child, cancelled: !flow.open,
            terminal: terminal ? output.fileDescriptor : nil)
        if flow.open { try GuestExecWire.send(.exit, [status], to: connection) { flow.open } }
    }

    private static func pumpInput(
        _ connection: Int32, into input: FileHandle, terminal: Bool, flow: StreamState
    ) throws {
        var ended = false
        var closed = false
        defer { if !terminal && !closed { try? input.close() } }
        while true {
            let (kind, bytes) = try GuestExecWire.receive(from: connection) { flow.open }
            switch kind {
            case .input where !ended:
                if !closed {
                    closed = try !writeInput(bytes, to: input.fileDescriptor, flow: flow)
                    if closed && !terminal { try? input.close() }
                }
            case .inputEnd where !ended && bytes.isEmpty:
                ended = true
                if terminal {
                    if !closed { _ = try writeInput([4], to: input.fileDescriptor, flow: flow) }
                } else if !closed {
                    try? input.close()
                    closed = true
                }
            case .resize where terminal:
                guard let size = try? JSONDecoder().decode(GuestExecWire.TerminalSize.self, from: Data(bytes)) else {
                    throw GuestExecWire.Failure("Invalid guest terminal size.")
                }
                var window = size.window
                _ = ioctl(input.fileDescriptor, TIOCSWINSZ, &window)
            default:
                throw GuestExecWire.Failure("Invalid guest command input.")
            }
        }
    }

    private static func writeInput(
        _ bytes: [UInt8], to descriptor: Int32, flow: StreamState
    ) throws -> Bool {
        var offset = 0
        while offset < bytes.count, try ready(descriptor, events: POLLOUT, flow: flow) {
            let count = bytes.withUnsafeBytes {
                write(descriptor, $0.baseAddress?.advanced(by: offset), $0.count - offset)
            }
            if count > 0 {
                offset += count
            } else if count < 0 {
                if errno == EPIPE || errno == EIO { return false }
                if errno != EINTR && errno != EAGAIN { throw GuestExecWire.Failure("Could not write guest input.") }
            }
        }
        return offset == bytes.count
    }

    private static func ready(
        _ descriptor: Int32, events: Int32, flow: StreamState, output: Bool = false
    ) throws -> Bool {
        var descriptor = pollfd(fd: descriptor, events: Int16(events), revents: 0)
        while flow.open {
            // An idle poll begun before drain mode says nothing about bytes written during child exit.
            let draining = output && flow.draining
            let count = poll(&descriptor, 1, 100)
            if count == 0 && draining { return false }
            if count > 0 { return true }
            if count < 0 && errno != EINTR { throw GuestExecWire.Failure("Could not monitor guest command I/O.") }
        }
        return false
    }

    private static func observeExit(_ child: pid_t, flow: StreamState) {
        // Keep the group leader's PID reserved until any disconnect cleanup has finished.
        while flow.open {
            var info = siginfo_t()
            let result = waitid(P_PID, id_t(child), &info, WEXITED | WNOHANG | WNOWAIT)
            if result == 0 && info.si_pid == child || result < 0 && errno != EINTR { return }
            usleep(20_000)
        }
    }

    private static func reap(_ child: pid_t, cancelled: Bool, terminal: Int32?) -> UInt8 {
        if cancelled {
            let foreground = terminal.map { tcgetpgrp($0) } ?? -1
            let otherGroup = foreground > 1 && foreground != child && foreground != getpgrp()
            if otherGroup { kill(-foreground, SIGHUP) }
            kill(-child, SIGTERM)
            usleep(300_000)
            if otherGroup { kill(-foreground, SIGKILL) }
            kill(-child, SIGKILL)
            kill(child, SIGKILL)
        }
        var result: Int32 = 0
        var waited: pid_t
        repeat { waited = waitpid(child, &result, 0) } while waited < 0 && errno == EINTR
        guard waited == child else { return 125 }
        let signal = result & 0x7f
        return UInt8(truncatingIfNeeded: signal == 0 ? result >> 8 : 128 + signal)
    }

    private final class StreamState: @unchecked Sendable {
        let peer: Int32
        private let lifetime: Int32
        private let lock = NSLock()
        private var isDraining = false
        private var isCancelled = false
        private var isFinished = false

        init(peer: Int32, lifetime: Int32) {
            self.peer = peer
            self.lifetime = lifetime
        }

        var draining: Bool { lock.withLock { isDraining } }
        var open: Bool {
            if lifetimeEnded(lifetime) { cancel() }
            return lock.withLock { !isFinished && !isCancelled }
        }

        func beginDrain() { lock.withLock { isDraining = true } }
        func finish() { lock.withLock { isFinished = true } }

        func cancel() {
            let needsShutdown = lock.withLock {
                guard !isFinished, !isCancelled else { return false }
                isCancelled = true
                return true
            }
            if needsShutdown { GuestExecWire.stop(peer) }
        }
    }

    private static func spawn(
        _ command: GuestExecWire.Command, executable: String, descriptors: [Int32]
    ) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        let failure = GuestExecWire.Failure("Could not prepare the guest command process.")
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw failure }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { throw failure }
        defer { posix_spawnattr_destroy(&attributes) }
        let terminal = command.terminal != nil
        let group = terminal ? POSIX_SPAWN_SETSID : POSIX_SPAWN_SETPGROUP
        let flags = Int16(
            truncatingIfNeeded: group | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT)
        var defaults = sigset_t()
        var mask = sigset_t()
        sigemptyset(&defaults)
        sigemptyset(&mask)
        for number in [SIGPIPE, SIGHUP, SIGINT, SIGQUIT, SIGTERM, SIGTSTP, SIGTTIN, SIGTTOU, SIGWINCH] {
            sigaddset(&defaults, number)
        }
        guard posix_spawnattr_setflags(&attributes, flags) == 0,
            terminal || posix_spawnattr_setpgroup(&attributes, 0) == 0,
            posix_spawnattr_setsigdefault(&attributes, &defaults) == 0,
            posix_spawnattr_setsigmask(&attributes, &mask) == 0
        else { throw failure }
        for (target, source) in descriptors.enumerated() {
            guard posix_spawn_file_actions_adddup2(&actions, source, Int32(target)) == 0 else { throw failure }
        }
        var child: pid_t = 0
        let argv = [executable, childArgument, terminal ? command.terminalType ?? "xterm" : ""] + command.arguments
        let environment = ProcessInfo.processInfo.environment.map { "\($0.key)=\($0.value)" }
        let status = try withArguments(environment) { env in
            try withArguments(argv) { pointers in
                posix_spawn(&child, executable, &actions, &attributes, pointers, env)
            }
        }
        guard status == 0 else { throw GuestExecWire.Failure("Could not launch the guest command (errno \(status)).") }
        return child
    }

    @MainActor
    static func runChild(_ arguments: ArraySlice<String>) -> Never {
        guard GuestInstall.isInstalled, geteuid() != 0, let type = arguments.first,
            chdir(FileManager.default.homeDirectoryForCurrentUser.path) == 0
        else { exit(126) }
        if !type.isEmpty {
            guard ioctl(STDIN_FILENO, TIOCSCTTY, 0) == 0 else { exit(126) }
            setenv("TERM", type, 1)
        }
        let command = Array(arguments.dropFirst())
        let shell = getpwuid(geteuid()).flatMap { $0.pointee.pw_shell }.map { String(cString: $0) } ?? "/bin/zsh"
        let argv = command.isEmpty ? [shell, "-i"] : command
        do {
            let failure = try withArguments(argv) { pointers in
                _ = execvp(argv[0], pointers)
                return errno
            }
            let diagnostic = "AgentVM-Guest: Could not start \(argv[0]) (errno \(failure)).\n"
            FileHandle.standardError.write(Data(diagnostic.utf8))
            exit(failure == ENOENT ? 127 : 126)
        } catch {
            exit(126)
        }
    }

    private static func withArguments<T>(
        _ arguments: [String], _ operation: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) throws -> T
    ) throws -> T {
        var pointers = arguments.map { strdup($0) }
        defer { for pointer in pointers { free(pointer) } }
        guard !pointers.contains(nil) else {
            throw GuestExecWire.Failure("Could not allocate guest command arguments.")
        }
        pointers.append(nil)
        return try pointers.withUnsafeMutableBufferPointer { try operation($0.baseAddress!) }
    }
}
