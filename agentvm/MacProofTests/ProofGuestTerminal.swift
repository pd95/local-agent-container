import Darwin
import Foundation
import Testing

@testable import AgentVM

@MainActor
final class ProofGuestTerminal {
    private let master: Int32
    private let expectedExit: Int32
    private var child: pid_t?
    private var output = Data()

    convenience init(
        command: URL, library: URL, name: String,
        arguments: [String] = ["/bin/sh", "-c", "echo PROOF_READY; exec /bin/sh -i"], expectedExit: Int32 = 19
    ) throws {
        let vmArguments = ["exec", "--name", name, "--tty", "--"] + arguments
        try self.init(command: command, library: library, vmArguments: vmArguments, expectedExit: expectedExit)
    }

    init(command: URL, library: URL, vmArguments: [String], expectedExit: Int32 = 0) throws {
        self.expectedExit = expectedExit
        let executable = try #require(Bundle.main.executableURL)
        let script = """
            before=$(/bin/stty -g) || exit 1
            command=$1
            shift
            /bin/bash "$command" vm "$@"
            status=$?
            after=$(/bin/stty -g) || exit 1
            if [ "$before" = "$after" ]; then
                printf 'PROOF_RESTORED_%s\\n' "$status"
            else
                printf 'PROOF_TERMIOS_MISMATCH_%s\\n' "$status"
            fi
            exit "$status"
            """
        let argv =
            [
                "/usr/bin/env", "AGENTVM_STATE_DIR=\(library.path)", "AGENTVM_RUNNER=\(executable.path)", "TERM=xterm",
                "/bin/bash", "-c", script, "agentvm-proof", command.path,
            ] + vmArguments
        var pointers = argv.map { strdup($0) }
        defer { for pointer in pointers { free(pointer) } }
        guard let program = pointers[0], !pointers.contains(nil) else {
            throw AgentVMError("Could not allocate the terminal proof arguments.")
        }
        pointers.append(nil)
        var terminal: Int32 = -1
        var size = winsize(ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0)
        let pid = pointers.withUnsafeMutableBufferPointer { argv in
            let args = argv.baseAddress!
            let pid = forkpty(&terminal, nil, nil, &size)
            if pid == 0 {
                execv(program, args)
                _exit(127)
            }
            return pid
        }
        guard pid > 0 else { throw AgentVMError("Could not create the Mac proof terminal.") }
        master = terminal
        child = pid
        guard fcntl(master, F_SETFL, O_NONBLOCK) == 0 else {
            stop()
            throw AgentVMError("Could not configure the Mac proof terminal.")
        }
    }

    func resize(rows: UInt16, columns: UInt16) throws {
        var size = winsize(ws_row: rows, ws_col: columns, ws_xpixel: 0, ws_ypixel: 0)
        guard ioctl(master, TIOCSWINSZ, &size) == 0 else { throw AgentVMError("Could not resize the proof terminal.") }
    }

    func write(_ bytes: [UInt8]) throws { try GuestExecWire.writeAll(bytes, to: master) }

    func expect(_ marker: String, seconds: Int = 12) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        let expected = Data(marker.utf8)
        let cursorQuery = Data([27, 91, 54, 110])
        var bytes = [UInt8](repeating: 0, count: 4_096)
        while output.range(of: expected) == nil, .now < deadline {
            let count = bytes.withUnsafeMutableBytes { read(master, $0.baseAddress, $0.count) }
            if count > 0 {
                let chunk = Data(bytes.prefix(count))
                output.append(chunk)
                if chunk.range(of: cursorQuery) != nil { try write([27, 91, 49, 59, 49, 82]) }
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(output.range(of: expected) != nil, "\(String(decoding: output.suffix(3000), as: UTF8.self))")
    }

    func awaitExit() async throws {
        let pid = try #require(child)
        let deadline = ContinuousClock.now + .seconds(8)
        var status: Int32 = 0
        while .now < deadline {
            if waitpid(pid, &status, WNOHANG) == pid {
                child = nil
                #expect(status >> 8 == expectedExit && status & 0x7f == 0)
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw AgentVMError("The Mac proof terminal did not exit.")
    }

    func stop() {
        close(master)
        if let child {
            kill(-child, SIGKILL)
            var status: Int32 = 0
            while waitpid(child, &status, 0) < 0 && errno == EINTR {}
            self.child = nil
        }
    }
}
