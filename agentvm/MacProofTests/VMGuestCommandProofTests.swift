import Darwin
import Foundation
import Testing

@testable import AgentVM

@MainActor
struct VMGuestCommandProofTests {
    private let name = "AgentVM Proof — Console-Free"
    private var checkout: URL {
        URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    @Test func parsesGuestWaitAndKeepsExecOptIn() throws {
        let arguments = ["--headless", "--allow-exec", "--wait-for-guest", "--guest-timeout", "15"]
        let flags = try VMStartFlags(arguments[...])
        #expect(flags.headless && flags.wait && flags.guestCommands == true && flags.timeout == 15)
        #expect(throws: AgentVMError.self) { try VMStartFlags(["--no-exec", "--wait-for-guest"][...]) }
        #expect(throws: AgentVMError.self) { try VMStartFlags(["--guest-timeout", "15"][...]) }
        #expect(throws: AgentVMError.self) { try VMStartFlags(["--allow-exec", "--no-exec"][...]) }
        let original = VMRecord(
            id: UUID(), name: name, release: "27.3", build: "proof", diskGiB: 80, cpuCount: 4, memoryGiB: 8)
        let saved = try JSONDecoder().decode(VMRecord.self, from: JSONEncoder().encode(original))
        #expect(!saved.allowsGuestCommandsOnStart)
        var enabled = saved
        enabled.guestCommandsOnStart = true
        #expect(!VMCloneOptions(vm: enabled).guestCommandsOnStart)
        #expect(!VMCloneOptions(upgrading: enabled).guestCommandsOnStart)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "console-free"))
    func timesOutAndInterruptsGuestWaitWithoutStoppingTheVM() async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let (work, leases) = try await seed.workingCopy(for: .guestWait)
        defer { for lease in leases.reversed() { lease.release() } }
        let checkpoint = try #require(try work.reservation())
        let original = try #require(try work.preparedVM(matching: checkpoint))
        let proofName = "AgentVM Proof — Guest Readiness"
        try VMRuntime(library: work.library, record: original).rename(proofName)
        let record = try #require(try work.library.records().first { $0.id == original.id })
        let runtime = VMRuntime(library: work.library, record: record)
        let start = ["start", "--name", proofName, "--headless", "--no-network", "--wait-for-guest"]
        do {
            var bootID: UUID?
            let interrupted = try await command(start + ["--allow-exec"], in: work.library) { process, _ in
                let deadline = ContinuousClock.now + .seconds(60)
                while runtime.status() == nil, process.isRunning, .now < deadline {
                    try await Task.sleep(for: .milliseconds(100))
                }
                bootID = try #require(runtime.status()).id
                try #require(process.isRunning)
                process.interrupt()
            }
            let boot = try #require(runtime.status())
            #expect(boot.id == bootID && (interrupted.status == SIGINT || interrupted.status == 128 + SIGINT))
            #expect(boot.guestCommandReadiness == .waiting && boot.consoleVisible == false)
            let timeout = try await command(start + ["--guest-timeout", "1"], in: work.library)
            #expect(timeout.status != 0 && timeout.diagnostics.contains("The VM is still running"))
            #expect(runtime.status()?.id == boot.id)
        } catch {
            try await retireUnavailableGuest(runtime)
            throw error
        }
        try await retireUnavailableGuest(runtime)
        try work.removeCloneWorkspace(matching: checkpoint, records: [record], revisions: [], workspace: .guestWait)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "console-free"))
    func startsOfflineWaitsAndExecutesWithAndWithoutATerminal() async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        try discardFailedDonor(in: seed)
        let account = VMGuestAccount(
            fullName: "Console-Free Proof", username: "execproof", installGuestAutomatically: true)
        let (work, leases) = try await seed.workingCopy(for: .consoleFree, guestAccount: account)
        defer { for lease in leases.reversed() { lease.release() } }
        let checkpoint = try #require(try work.reservation())
        let prepared = try #require(try work.preparedVM(matching: checkpoint))
        let library = work.library
        let sourceRuntime = VMRuntime(library: library, record: prepared)
        let progress = RestoreProofProgress()
        progress.title = "Preparing the console-free proof guest…"
        progress.show()
        defer { progress.close() }
        let password = UUID().uuidString + "aA7!"
        _ = try await VMGuestSetupCoordinator(runtime: sourceRuntime).runAutomaticSetup(
            password: password, until: .retired
        ) { phase in
            progress.title = phase.rawValue
        }
        let source = try useRetiredDonor(sourceRuntime, work: work, matching: checkpoint)

        let base = try VMBaseStore(library: library).save(source: source, name: "AgentVM Proof — Console-Free Base")
        let created = try await command(
            ["create", "--base", base.name, "--name", name, "--exec", "enabled"], in: library)
        try #require(created.status == 0, "\(created.diagnostics)")
        let clone = try #require(try library.records().first { $0.name == name })
        let runtime = VMRuntime(library: library, record: clone)
        try #require(clone.allowsGuestCommandsOnStart)
        do {
            try await verifyStartupAndCommands(runtime, progress: progress, proofPassword: password)
        } catch {
            try await retireUnavailableGuest(runtime)
            try work.removeCloneWorkspace(
                matching: checkpoint, records: [source, clone], revisions: [base], workspace: .consoleFree)
            throw error
        }
        try work.removeCloneWorkspace(
            matching: checkpoint, records: [source, clone], revisions: [base], workspace: .consoleFree)
    }

    private func useRetiredDonor(
        _ runtime: VMRuntime, work: AssistedRestoreCheckpoint, matching checkpoint: AssistedRestoreCheckpoint.Record
    ) throws -> VMRecord {
        let locks = try runtime.lockStoppedRecord(busy: "The proof donor is still running.")
        defer { for lock in locks.reversed() { lock.release() } }
        let journal = try #require(try runtime.readGuestSetupJournal())
        try #require(journal.phase == .retired && journal.provesRetirement)
        try #require(runtime.hasCleanShutdown(bootID: journal.request.bootID))
        try #require(try work.preparedVM(matching: checkpoint, alreadyLocked: true) == runtime.record)
        var source = runtime.record
        source.guestAccount = nil
        source.networkOnStart = false
        try work.library.write(source, to: runtime.directory.appending(path: "vm.json"))
        return source
    }

    private func discardFailedDonor(in seed: AssistedRestoreCheckpoint) throws {
        guard let prior = try? seed.openOwnedWorkspace(.consoleFree), let checkpoint = try prior.reservation(),
            let source = try prior.preparedVM(matching: checkpoint)
        else { return }
        let runtime = VMRuntime(library: prior.library, record: source)
        guard source.guestAccount?.username == "execproof" || source.guestAccount == nil,
            try VMBaseStore(library: prior.library).revisions().isEmpty,
            !VMFileLock.isHeld(at: runtime.lock)
        else { return }
        try prior.removeCloneWorkspace(matching: checkpoint, records: [source], revisions: [], workspace: .consoleFree)
    }

    private func verifyStartupAndCommands(
        _ runtime: VMRuntime, progress: RestoreProofProgress, proofPassword: String
    ) async throws {
        let library = runtime.library
        progress.title = "Starting the disposable clone and verifying guest commands…"
        let start = ["start", "--name", name, "--headless", "--no-network"]
        let declined = try await command(start + ["--no-exec", "--wait-for-guest"], in: library)
        #expect(declined.status != 0 && runtime.status() == nil)
        let started = try await command(
            start + ["--wait-for-guest", "--guest-timeout", "120"], in: library, seconds: 180)
        try #require(started.status == 0, "\(started.diagnostics)")
        let boot = try #require(runtime.status())
        try #require(!boot.networkConnected && boot.networkAttached == false && boot.guestCommandReadiness == .ready)
        #expect(boot.consoleVisible == false)

        let exec = ["exec", "--name", name]
        let input = Data((0..<131_072).map { UInt8(truncatingIfNeeded: $0) })
        let streamed = try await command(
            exec + ["--", "/bin/sh", "-c", "/usr/bin/tee /dev/stderr; printf proof-stderr >&2; exit 37"],
            in: library, input: input)
        #expect(streamed.status == 37)
        #expect(streamed.output == input)
        #expect(streamed.errorOutput == input + Data("proof-stderr".utf8))
        try await verifyBackpressure(exec, in: library, progress: progress)
        let wrong = try await command(["exec", "--name", name + " Other", "--", "/usr/bin/true"], in: library)
        #expect(wrong.status != 0 && wrong.diagnostics.contains("No VM named"))
        let socket = try #require(boot.guestCommandSocket)
        let wrongBoot = VMGuestCommandLocal.Selection(
            version: GuestExecWire.version, vm: runtime.record.id, boot: UUID())
        let (descriptor, reply) = try VMGuestCommandLocal.connect(
            path: socket, selecting: wrongBoot, deadline: .now + .seconds(3))
        close(descriptor)
        #expect(reply == .wrongVM)

        let background = try await command(
            exec + ["--", "/bin/sh", "-c", "sleep 5 & exit 37"], in: library, seconds: 4)
        #expect(background.status == 37)

        let terminal = try ProofGuestTerminal(
            command: checkout.appending(path: "agentctl"), library: library.root, name: name)
        defer { terminal.stop() }
        try await terminal.expect("PROOF_READY")
        try terminal.resize(rows: 42, columns: 93)
        try terminal.write(Array("stty size\n".utf8))
        try await terminal.expect("42 93")
        try terminal.write(Array("sleep 30\n".utf8))
        try await Task.sleep(for: .milliseconds(250))
        try terminal.write([3])
        try terminal.write(Array("echo PROOF_$((1 + 1))\n".utf8))
        try await terminal.expect("PROOF_2")
        try terminal.write(Array("exit 19\n".utf8))
        try await terminal.expect("PROOF_RESTORED_19")
        try await terminal.awaitExit()
        #expect(runtime.status()?.id == boot.id)
        #expect(runtime.status()?.consoleVisible == false)

        progress.title = "Opening the console for the same boot…"
        let opened = try await command(["console", "--name", name], in: library)
        try #require(opened.status == 0)
        let deadline = ContinuousClock.now + .seconds(8)
        while runtime.status()?.consoleVisible != true, .now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(runtime.status()?.consoleVisible == true && runtime.status()?.id == boot.id)
        progress.title = "Shutting down the proof guest from macOS…"
        _ = try await command(
            exec + ["--", "/usr/bin/sudo", "-S", "-p", "", "/sbin/shutdown", "-h", "now"],
            in: library, input: Data((proofPassword + "\n").utf8))
        try await awaitStopped(runtime, boot: boot)

        let overridden = try await command(start + ["--no-exec"], in: library, seconds: 65)
        try #require(overridden.status == 0, "\(overridden.diagnostics)")
        let disabled = try #require(runtime.status())
        #expect(disabled.id != boot.id && disabled.guestCommandSocket == nil)
        #expect(try library.records().first(where: { $0.id == runtime.record.id })?.allowsGuestCommandsOnStart == true)
        let shouldWait = try await command(start + ["--wait-for-guest"], in: library)
        #expect(shouldWait.status != 0 && runtime.status()?.id == disabled.id)
        let stopped = try await command(["stop", "--name", name], in: library)
        try #require(stopped.status == 0 && stopped.text.contains("Guest shutdown requested"))
        progress.title = "Removing the disposable proof clone…"
        try await retireUnavailableGuest(runtime)
    }

    private func verifyBackpressure(_ exec: [String], in library: VMLibrary, progress: RestoreProofProgress)
        async throws
    {
        progress.title = "Checking stalled command input and output…"
        let input = Data(repeating: 0, count: 8 * 1_048_576)
        let blockedInput = try await command(
            exec + ["--", "/bin/sh", "-c", "echo $$; exec /bin/sleep 45"], in: library, input: input
        ) { process, outputFile in
            try await waitForOutput(at: outputFile)
            try await Task.sleep(for: .milliseconds(500))
            process.terminate()
        }
        try await verifyCancellation(
            blockedInput, pidOutput: blockedInput.text, direction: "stdin", exec: exec, in: library)

        let blockedOutput = try await command(
            exec + ["--", "/bin/sh", "-c", "echo $$ >&2; sleep 1; exec /usr/bin/yes output"],
            in: library, hold: .cancelAfter(.seconds(2)))
        try await verifyCancellation(
            blockedOutput, pidOutput: blockedOutput.diagnostics, direction: "stdout", exec: exec, in: library)

        let delayed = try await command(
            exec + ["--", "/bin/sh", "-c", "sleep 35; wc -c || exit; printf final-out; printf final-err >&2; exit 37"],
            in: library, input: input, seconds: 60)
        #expect(delayed.status == 37)
        #expect(delayed.text.trimmingCharacters(in: .whitespacesAndNewlines) == "8388608\nfinal-out")
        #expect(delayed.diagnostics == "final-err")

        let writer =
            "echo writing >&2; sleep 1; dd if=/dev/zero bs=1048576 count=8 2>/dev/null; "
            + "printf final-out; printf final-err >&2; exit 37"
        let slowOutput = try await command(
            exec + ["--", "/bin/sh", "-c", writer], in: library, hold: .readAfter(.seconds(35)))
        #expect(slowOutput.status == 37)
        #expect(slowOutput.output == input + Data("final-out".utf8))
        #expect(slowOutput.diagnostics == "writing\nfinal-err")
    }

    private func verifyCancellation(
        _ result: Result, pidOutput: String, direction: String, exec: [String], in library: VMLibrary
    ) async throws {
        let pid = try #require(Int32(pidOutput.trimmingCharacters(in: .newlines)))
        let awaitDeath = """
            for attempt in 1 2 3; do
                kill -0 "$1" 2>/dev/null || exit 0
                sleep 1
            done
            ps -o pid=,ppid=,stat=,comm= -p "$1"
            exit 1
            """
        let cancellation = try await command(
            exec + ["--", "/bin/sh", "-c", awaitDeath, "proof", String(pid)],
            in: library)
        #expect(result.status == 128 + SIGTERM)
        let diagnostic = "\(direction) blocked: \(cancellation.text) \(cancellation.diagnostics)"
        try #require(cancellation.status == 0, "\(diagnostic)")
    }

    private func waitForOutput(at path: URL) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while (try? Data(contentsOf: path).isEmpty) != false, .now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(!(try Data(contentsOf: path)).isEmpty)
    }

    private func retireUnavailableGuest(_ runtime: VMRuntime) async throws {
        guard let boot = runtime.status() else { return }
        try runtime.request(.stop, boot: boot)
        let deadline = ContinuousClock.now + .seconds(35)
        while VMFileLock.isHeld(at: runtime.lock), .now < deadline {
            if runtime.status()?.shutdown == .forceAvailable { try runtime.request(.forceStop, boot: boot) }
            try await Task.sleep(for: .milliseconds(150))
        }
        try #require(!VMFileLock.isHeld(at: runtime.lock), "The disposable Guest readiness VM is still running.")
    }

    private func awaitStopped(_ runtime: VMRuntime, boot: VMBoot) async throws {
        let deadline = ContinuousClock.now + .seconds(75)
        while VMFileLock.isHeld(at: runtime.lock), .now < deadline {
            try await Task.sleep(for: .milliseconds(250))
        }
        try #require(runtime.hasCleanShutdown(bootID: boot.id), "The guest did not record a clean shutdown.")
    }

    private struct Result {
        let status: Int32
        let output: Data
        let errorOutput: Data

        var text: String { String(decoding: output, as: UTF8.self) }
        var diagnostics: String { String(decoding: errorOutput, as: UTF8.self) }
    }

    private enum OutputHold {
        case readAfter(Duration)
        case cancelAfter(Duration)
    }

    private func command(
        _ arguments: [String], in library: VMLibrary, input: Data = Data(), seconds: Int = 15,
        hold: OutputHold? = nil,
        during: ((Process, URL) async throws -> Void)? = nil
    ) async throws -> Result {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let inputFile = root.appending(path: "input")
        let outputFile = root.appending(path: "output")
        let errorFile = root.appending(path: "error")
        try input.write(to: inputFile)
        try Data().write(to: outputFile)
        try Data().write(to: errorFile)
        let process = Process()
        process.executableURL = URL(filePath: "/bin/bash")
        process.arguments = [checkout.appending(path: "agentctl").path, "vm"] + arguments
        var environment = runnerEnvironment()
        environment["AGENTVM_STATE_DIR"] = library.root.path
        environment["AGENTVM_RUNNER"] = try #require(Bundle.main.executableURL).path
        process.environment = environment
        let readers = try [
            FileHandle(forReadingFrom: inputFile), FileHandle(forWritingTo: outputFile),
            FileHandle(forWritingTo: errorFile),
        ]
        defer { for handle in readers { try? handle.close() } }
        process.standardInput = readers[0]
        let outputPipe = hold.map { _ in Pipe() }
        process.standardOutput = outputPipe?.fileHandleForWriting ?? readers[1]
        process.standardError = readers[2]
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        try outputPipe?.fileHandleForWriting.close()
        try await during?(process, outputFile)
        var drain: Task<Data, any Error>?
        if let hold, let outputPipe {
            try await waitForOutput(at: errorFile)
            switch hold {
            case .readAfter(let duration):
                try await Task.sleep(for: duration)
            case .cancelAfter(let duration):
                try await Task.sleep(for: duration)
                process.terminate()
            }
            let reader = outputPipe.fileHandleForReading
            drain = Task.detached { try reader.readToEnd() ?? Data() }
        }
        let deadline = ContinuousClock.now + .seconds(seconds)
        while process.isRunning, .now < deadline { try await Task.sleep(for: .milliseconds(100)) }
        try #require(!process.isRunning, "The proof CLI did not finish.")
        let output = if let drain { try await drain.value } else { try Data(contentsOf: outputFile) }
        return try Result(status: process.terminationStatus, output: output, errorOutput: Data(contentsOf: errorFile))
    }
}
