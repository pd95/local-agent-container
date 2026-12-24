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

    @Test func relayAuthorizationIsBoundToOneVMAndCanBeDisabledWhileStopped() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let library = VMLibrary(root: root)
        let record = VMRecord(
            id: UUID(), name: "Relay Proof", release: "27.3", build: "proof", diskGiB: 80, cpuCount: 4, memoryGiB: 8)
        let runtime = VMRuntime(library: library, record: record)
        try FileManager.default.createDirectory(at: runtime.directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let permission = VMRelayAuthorization(id: UUID(), vm: record.id, registration: UUID(), guestUser: 501)
        try runtime.authorizeRelay(permission)
        #expect(try runtime.relayAuthorization() == permission)

        let other = VMRecord(
            id: UUID(), name: "Other VM", release: "27.3", build: "proof", diskGiB: 80, cpuCount: 4, memoryGiB: 8)
        let clone = VMRuntime(library: library, record: other)
        try FileManager.default.copyItem(at: runtime.directory, to: clone.directory)
        #expect(try clone.relayAuthorization() == nil)
        try runtime.disableRelay()
        try runtime.disableRelay()
        #expect(try runtime.relayAuthorization() == nil)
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

    private func discardFailedDonor(
        in seed: AssistedRestoreCheckpoint, workspace: AssistedRestoreCheckpoint.Workspace = .consoleFree
    ) throws {
        guard let prior = try? seed.openOwnedWorkspace(workspace), let checkpoint = try prior.reservation(),
            let source = try prior.preparedVM(matching: checkpoint)
        else { return }
        let runtime = VMRuntime(library: prior.library, record: source)
        guard source.guestAccount?.username == "execproof" || source.guestAccount == nil,
            try VMBaseStore(library: prior.library).revisions().isEmpty,
            !VMFileLock.isHeld(at: runtime.lock)
        else { return }
        try prior.removeCloneWorkspace(matching: checkpoint, records: [source], revisions: [], workspace: workspace)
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
        hold: OutputHold? = nil, step: String? = nil,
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
        if process.isRunning, let step {
            let output = try Data(contentsOf: outputFile).suffix(1200)
            let errors = try Data(contentsOf: errorFile).suffix(1200)
            let diagnostics = String(decoding: output + errors, as: UTF8.self)
            throw AgentVMError("The proof CLI did not finish during \(step).\n\(diagnostics)")
        }
        try #require(!process.isRunning, "The proof CLI did not finish.")
        let output = if let drain { try await drain.value } else { try Data(contentsOf: outputFile) }
        return try Result(status: process.terminationStatus, output: output, errorOutput: Data(contentsOf: errorFile))
    }
}

#if DEBUG
    extension VMGuestCommandProofTests {
        @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "openai-live"))
        func runsSignedOutDesktopCodexAndRestoresItsDefault() async throws {
            let installers = checkout.appending(path: "agentvm/.build/openai-proof-installers")
            let codex = installers.appending(path: "codex-package-aarch64-apple-darwin.tar.gz")
            let desktop = installers.appending(path: "chatgpt-desktop.zip")
            try #require(FileManager.default.fileExists(atPath: codex.path), "Stage the full Codex release archive.")
            try #require(FileManager.default.fileExists(atPath: desktop.path), "Stage the official ChatGPT app zip.")
            try await withOpenAIRouteProofVMs(["Desktop"]) { runtimes, progress in
                let runtime = runtimes[0]
                let boot = try await startOpenAIRouteProofVM(runtime)
                let exec = ["exec", "--name", runtime.record.name, "--", "/bin/sh", "-ec"]
                progress.title = "Installing the signed Codex CLI and ChatGPT app in the disposable VM…"
                try await prepareDesktopProof(runtime, exec: exec, codex: codex, desktop: desktop)
                progress.title = "Enable Relay in the VM toolbar, then use it as the default from AgentVM-Guest."
                try runtime.request(.console, boot: boot)
                let configured = """
                    /usr/bin/grep -q '^model_provider *= *"agentvm_chatgpt_' "$HOME/.codex/config.toml"
                    """
                try await waitForDesktopProof(
                    runtime, exec: exec, script: configured, step: "guest menu selects the relay as the default")
                try #require(runtime.status()?.relay?.phase == .ready)
                let open = "/usr/bin/open \"$HOME/Applications/ChatGPT.app\""
                let launched = try await command(exec + [open], in: runtime.library)
                try #require(launched.status == 0, "\(launched.diagnostics)")
                progress.title = "Ask desktop Codex for DESKTOP, RELAY, and VERIFIED joined by underscores."
                let response = """
                    test ! -s "$HOME/.codex/auth.json"
                    /usr/bin/find "$HOME/.codex/sessions" -name '*.jsonl' -exec /usr/bin/awk '
                        /"role"[[:space:]]*:[[:space:]]*"assistant"/ && /"output_text"/ \\
                            && /DESKTOP_RELAY_VERIFIED/ { print "DESKTOP_RELAY_VERIFIED" }
                    ' {} + | /usr/bin/grep -qFx DESKTOP_RELAY_VERIFIED
                    """
                try await waitForDesktopProof(
                    runtime, exec: exec, script: response, step: "signed-out Desktop Codex receives a real reply")
                let laterEdit = "printf '\\n# desktop proof later edit\\n' >> \"$HOME/.codex/config.toml\""
                let written = try await command(exec + [laterEdit], in: runtime.library)
                try #require(written.status == 0)
                progress.title = "Choose Restore Previous Codex Default in AgentVM-Guest."
                let restored = """
                    file="$HOME/.codex/config.toml"
                    /usr/bin/grep -Eq '^model_provider *= *"openai"' "$file"
                    /usr/bin/grep -Eq '^model *= *"gpt-6.2-sol"' "$file"
                    /usr/bin/grep -Fq '# desktop proof later edit' "$file"
                    ! /usr/bin/grep -Eq '^model_catalog_json|agentvm_chatgpt_' "$file"
                    """
                try await waitForDesktopProof(
                    runtime, exec: exec, script: restored, step: "previous settings return and the later edit survives")
                let latest = try #require(runtime.status())
                #expect(latest.id == boot.id && latest.networkAttached == false)
                let disabled = try await command(
                    ["codex", "--name", runtime.record.name, "--disable-relay"], in: runtime.library)
                #expect(disabled.status == 0, "\(disabled.diagnostics)")
            }
        }

        private func prepareDesktopProof(_ runtime: VMRuntime, exec: [String], codex: URL, desktop: URL) async throws {
            let installCLI = """
                bin="$HOME/.local/bin"
                release="$HOME/.codex/packages/standalone/releases/desktop-proof"
                mkdir -p "$bin" "$release" "$HOME/Applications"
                tar -xzf - -C "$release"
                test -f "$release/codex-package.json"
                /usr/bin/codesign --verify --strict \\
                  -R '=anchor apple generic and certificate leaf[subject.OU] = "2DC432GLL2"' "$release/bin/codex"
                ln -s "$release" "$HOME/.codex/packages/standalone/current"
                ln -s "$HOME/.codex/packages/standalone/current/bin/codex" "$bin/codex"
                printf '%s\\n' 'model_provider = "openai"' 'model = "gpt-6.2-sol"' \\
                  > "$HOME/.codex/config.toml"
                test ! -e "$HOME/.codex/auth.json"
                """
            let cli = try await command(
                exec + [installCLI], in: runtime.library, input: Data(contentsOf: codex, options: .mappedIfSafe),
                seconds: 150, step: "installing the signed CLI")
            try #require(cli.status == 0, "\(cli.diagnostics)")
            let installDesktop = """
                archive=$(/usr/bin/mktemp -t agentvm-chatgpt)
                trap '/bin/rm -f "$archive"' EXIT
                /bin/cat > "$archive"
                /usr/bin/ditto -x -k "$archive" "$HOME/Applications"
                /usr/bin/codesign --verify --deep --strict \\
                  -R '=anchor apple generic and certificate leaf[subject.OU] = "2DC432GLL2"' \\
                  "$HOME/Applications/ChatGPT.app"
                """
            let app = try await command(
                exec + [installDesktop], in: runtime.library, input: Data(contentsOf: desktop, options: .mappedIfSafe),
                seconds: 150, step: "installing the signed desktop app")
            try #require(app.status == 0, "\(app.diagnostics)")
        }

        private func waitForDesktopProof(_ runtime: VMRuntime, exec: [String], script: String, step: String)
            async throws
        {
            let deadline = ContinuousClock.now + .seconds(210)
            repeat {
                let probe = try await command(exec + [script], in: runtime.library)
                if probe.status == 0 { return }
                try await Task.sleep(for: .seconds(2))
            } while .now < deadline
            throw AgentVMError("The desktop proof timed out during \(step).")
        }

        @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "openai-live"))
        func runsRealCodexAndAShellCommandInADisconnectedGuest() async throws {
            let archive = checkout.appending(
                path: "agentvm/.build/openai-proof-installers/codex-package-aarch64-apple-darwin.tar.gz")
            try #require(FileManager.default.fileExists(atPath: archive.path), "Stage the full Codex release archive.")
            let profilePath = ".codex"
            try await withOpenAIRouteProofVMs(["Live"]) { runtimes, progress in
                let runtime = runtimes[0]
                let boot = try await startOpenAIRouteProofVM(runtime)
                progress.title = "Installing the official Codex package in the disposable offline guest…"
                let installer = """
                    bin="$HOME/.local/bin"
                    standalone="$HOME/.codex/packages/standalone"
                    release="$standalone/releases/agentvm-proof-aarch64-apple-darwin"
                    mkdir -p "$bin" "$standalone/releases"
                    mkdir "$release"
                    tar -xzf - -C "$release"
                    test -f "$release/codex-package.json"
                    for binary in codex codex-code-mode-host; do
                      codesign --verify --strict \\
                        -R '=anchor apple generic and certificate leaf[subject.OU] = "2DC432GLL2"' \\
                        "$release/bin/$binary"
                    done
                    ln -s "$release" "$standalone/current"
                    ln -s "$standalone/current/bin/codex" "$bin/codex"
                    profile="$HOME/$1"
                    mkdir -p "$profile"
                    chmod 700 "$profile"
                    printf '%s\\n' '[tui]' 'fullscreen_transcript = false' > "$profile/config.toml"
                    printf '\\n[projects."%s"]\\ntrust_level = "trusted"\\n' "$HOME" >> "$profile/config.toml"
                    printf '%s\\n' '{"OPENAI_API_KEY":"synthetic-native-fixture"}' > "$HOME/.codex/auth.json"
                    cp "$profile/config.toml" "$HOME/agentvm-expected-config.toml"
                    cp "$HOME/.codex/auth.json" "$HOME/agentvm-expected-auth.json"
                    """
                let installed = try await command(
                    ["exec", "--name", runtime.record.name, "--", "/bin/sh", "-ec", installer, "proof", profilePath],
                    in: runtime.library, input: Data(contentsOf: archive, options: .mappedIfSafe), seconds: 130)
                try #require(installed.status == 0, "\(installed.diagnostics)")
                let versionArguments = [
                    "exec", "--name", runtime.record.name, "--", "/bin/sh", "-c",
                    "\"$HOME/.local/bin/codex\" --version",
                ]
                let version = try await command(versionArguments, in: runtime.library)
                try #require(version.status == 0 && version.text.contains("codex-cli "), "\(version.diagnostics)")
                progress.title = "Running Codex with the Mac’s ChatGPT plan and checking its guest shell command…"
                let prompt =
                    "Call the shell tool to run `echo AGENTVM_PROOF_SHELL > \"$HOME/agentvm-codex-proof.txt\"`. "
                    + "Then reply with AGENTVM_PROOF_FINAL. The file must be created using the shell tool."
                let catalog = try await command(["chatgpt", "models"], in: runtime.library, seconds: 45)
                try #require(catalog.status == 0, "\(catalog.diagnostics)")
                let models = catalog.text.split(whereSeparator: \.isNewline).map(String.init)
                let model = try #require(models.contains("gpt-6.2-sol") ? "gpt-6.2-sol" : models.first)
                let arguments = [
                    "codex", "--name", runtime.record.name, "--online", "--model", model, "--",
                    "--config", "approval_policy=\"never\"", "exec", "--sandbox", "workspace-write",
                    "--skip-git-repo-check", "--json",
                ]
                let response = try await command(arguments + [prompt], in: runtime.library, seconds: 180)
                let (thread, items) = try completedCodexTurn(response)
                let completed = items.contains {
                    $0["type"] as? String == "agent_message"
                        && ($0["text"] as? String)?.contains("AGENTVM_PROOF_FINAL") == true
                }
                let final = items.filter { $0["type"] as? String == "agent_message" }
                    .compactMap { $0["text"] as? String }.joined(separator: "\n")
                #expect(completed, "Model \(model) returned: \(final.prefix(320))")
                let verification = """
                    profile="$HOME/\(profilePath)"
                    cmp -s "$profile/config.toml" "$HOME/agentvm-expected-config.toml" &&
                    cmp -s "$HOME/.codex/auth.json" "$HOME/agentvm-expected-auth.json" &&
                    cat "$HOME/agentvm-codex-proof.txt"
                    """
                let clean = try await command(
                    ["exec", "--name", runtime.record.name, "--", "/bin/sh", "-c", verification],
                    in: runtime.library)
                let trace = items.compactMap { try? JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]) }
                    .map { String(decoding: $0, as: UTF8.self) }.joined(separator: "\n")
                #expect(
                    clean.status == 0 && clean.text == "AGENTVM_PROOF_SHELL\n",
                    "\(clean.diagnostics)\nCodex proof items:\n\(trace.prefix(2500))")
                progress.title = "Resuming the same Codex thread through a fresh offline route…"
                let followup = "What marker did I originally ask you to write? Answer from the conversation."
                let resumed = try await command(
                    arguments + ["resume", thread, followup], in: runtime.library, seconds: 180)
                let (resumedThread, resumedItems) = try completedCodexTurn(resumed)
                #expect(resumedThread == thread)
                let retainedContext = resumedItems.contains {
                    $0["type"] as? String == "agent_message"
                        && ($0["text"] as? String)?.contains("AGENTVM_PROOF_SHELL") == true
                }
                #expect(retainedContext)
                let preserved = try await command(
                    ["exec", "--name", runtime.record.name, "--", "/bin/sh", "-c", verification], in: runtime.library)
                #expect(preserved.status == 0)
                let alternate = try #require(
                    models.first(where: { $0 != model }), "The TTY proof needs two models in the signed-in catalog.")
                progress.title = "Switching models inside one interactive offline Codex session…"
                try await verifyLiveModelSwitch(runtime, from: model, to: alternate)
                progress.title = "Using the live ChatGPT connection from native guest Codex…"
                try await verifyLiveSharedCodex(runtime, profile: profilePath)
                #expect(runtime.status()?.id == boot.id && runtime.status()?.networkAttached == false)
                progress.title = "Checking the saved relay across a connected headless restart…"
                try await verifySavedRelay(runtime, offlineBoot: boot)
            }
        }

        private func verifySavedRelay(_ runtime: VMRuntime, offlineBoot: VMBoot) async throws {
            let name = runtime.record.name
            let cli = ["exec", "--name", name, "--"]
            let user = try await command(cli + ["/usr/bin/id", "-u"], in: runtime.library)
            try #require(user.status == 0)
            let uid = try #require(UInt32(user.text.trimmingCharacters(in: .whitespacesAndNewlines)))
            let account = try VMChatGPTCommand.selectedRelayAccount()
            let permission = VMRelayAuthorization(
                id: UUID(), vm: runtime.record.id, registration: account.id, guestUser: uid)
            try runtime.authorizeRelay(permission)
            try await verifySavedRelayTurn(runtime, cli: cli, boot: offlineBoot)
            try await retireUnavailableGuest(runtime)

            let connected = try await runtime.start(showConsole: false, offline: false)
            try #require(connected.id != offlineBoot.id && connected.networkConnected)
            try await VMGuestCommandClient.wait(for: runtime, boot: connected, seconds: 85)
            try await verifySavedRelayTurn(runtime, cli: cli, boot: connected)
            let internet = [
                "/usr/bin/curl", "--silent", "--fail", "--output", "/dev/null", "--max-time", "15",
                "https://www.apple.com/",
            ]
            let access = try await command(cli + internet, in: runtime.library, seconds: 20)
            #expect(access.status == 0, "\(access.diagnostics)")
            let loopbackOnly = """
                port=$(/usr/bin/sed -nE 's@.*base_url="http://127[.]0[.]0[.]1:([0-9]+)/v1".*@\\1@p' \\
                  "$HOME/.codex/\(GuestOpenAIRoute.profileFile)")
                interface=$(/sbin/route -n get default | /usr/bin/awk '$1 == "interface:" { print $2 }')
                address=$(/usr/sbin/ipconfig getifaddr "$interface")
                test -n "$port" && test -n "$address"
                /usr/bin/nc -z -G 2 127.0.0.1 "$port"
                ! /usr/bin/nc -z -G 2 "$address" "$port"
                """
            let local = try await command(cli + ["/bin/sh", "-ec", loopbackOnly], in: runtime.library)
            #expect(local.status == 0, "\(local.diagnostics)")
            try await verifyRelaySurvivesNetworkChange(runtime, cli: cli, boot: connected)
            let revoked = try await command(["codex", "--name", name, "--disable-relay"], in: runtime.library)
            try #require(revoked.status == 0, "\(revoked.diagnostics)")
            #expect(try runtime.relayAuthorization() == nil)
            #expect(runtime.status()?.relay?.runnerActive != true && runtime.status()?.networkAttached == true)
        }

        private func verifyRelaySurvivesNetworkChange(_ runtime: VMRuntime, cli: [String], boot: VMBoot) async throws {
            let digest = ["/bin/sh", "-c", "/usr/bin/shasum \"$HOME/.codex/\(GuestOpenAIRoute.profileFile)\""]
            let before = try await command(cli + digest, in: runtime.library)
            try #require(before.status == 0)
            try runtime.request(.detachRelayProofNetwork, boot: boot)
            let detached = try await waitForRelayNetwork(runtime, boot: boot, attached: false)
            try await verifySavedRelayTurn(runtime, cli: cli, boot: detached)
            try runtime.request(.attachRelayProofNetwork, boot: boot)
            let attached = try await waitForRelayNetwork(runtime, boot: boot, attached: true)
            let after = try await command(cli + digest, in: runtime.library)
            #expect(after.status == 0 && after.output == before.output)
            try await verifySavedRelayTurn(runtime, cli: cli, boot: attached)
        }

        private func waitForRelayNetwork(_ runtime: VMRuntime, boot: VMBoot, attached: Bool) async throws -> VMBoot {
            let deadline = ContinuousClock.now + .seconds(12)
            repeat {
                let current = try #require(runtime.status())
                try #require(current.id == boot.id && current.relay?.phase == .ready)
                if current.networkConnected == attached, current.networkAttached == attached { return current }
                try await Task.sleep(for: .milliseconds(150))
            } while .now < deadline
            throw AgentVMError("The proof VM did not apply the network change.")
        }

        private func verifySavedRelayTurn(_ runtime: VMRuntime, cli: [String], boot: VMBoot) async throws {
            let deadline = ContinuousClock.now + .seconds(55)
            while runtime.status()?.relay?.phase != .ready, .now < deadline {
                if runtime.status()?.relay?.phase == .unavailable { break }
                try await Task.sleep(for: .milliseconds(150))
            }
            let ready = try #require(runtime.status())
            try #require(ready.relay?.phase == .ready, "\(ready.relay?.detail ?? "Missing relay state.")")
            try #require(ready.id == boot.id && ready.networkAttached == boot.networkConnected)
            #expect(ready.consoleVisible == false)
            let script = """
                exec "$HOME/.local/bin/codex" --profile \(GuestOpenAIRoute.profileName) \\
                  exec --skip-git-repo-check --json 'Reply with AGENTVM_SAVED_OK. Use no tools.'
                """
            let result = try await command(cli + ["/bin/sh", "-ec", script], in: runtime.library, seconds: 100)
            let (_, items) = try completedCodexTurn(result)
            #expect(items.contains { ($0["text"] as? String)?.contains("AGENTVM_SAVED_OK") == true })
        }

        private func verifyLiveModelSwitch(_ runtime: VMRuntime, from initial: String, to alternate: String)
            async throws
        {
            let arguments = [
                "codex", "--name", runtime.record.name, "--online", "--tty", "--model", initial, "--",
                "Reply with the words PROOF and ALPHA joined by an underscore. No tools.",
            ]
            let terminal = try ProofGuestTerminal(
                command: checkout.appending(path: "agentctl"), library: runtime.library.root, vmArguments: arguments)
            defer { terminal.stop() }
            func submit(_ line: String) async throws {
                try terminal.write(Array(line.utf8))
                try await Task.sleep(for: .milliseconds(400))
                try terminal.write([13])
            }
            try await terminal.expect("PROOF_ALPHA", seconds: 120)
            try await submit("/model")
            try await terminal.expect("Select Model")
            try terminal.write([27])
            try await Task.sleep(for: .milliseconds(300))
            try await submit("/model \(alternate)")
            try await terminal.expect("Model changed to \(alternate)")
            try await submit("Reply with the words PROOF and BRAVO joined by an underscore. No tools.")
            try await terminal.expect("PROOF_BRAVO", seconds: 120)
            try await submit("!sleep 1; printf 'LOCAL_%s\\n' DONE")
            try await terminal.expect("LOCAL_DONE")
            try await terminal.expect("You ran")
            try await submit("/ps")
            try await terminal.expect("No background terminals running.")
            try await submit("/exit")
            try await terminal.expect("PROOF_RESTORED_0")
            try await terminal.awaitExit()
        }

        private func verifyLiveSharedCodex(_ runtime: VMRuntime, profile: String) async throws {
            let serve = ["codex", "--name", runtime.record.name, "--online", "--serve"]
            let result = try await command(serve, in: runtime.library, seconds: 25) { owner, output in
                let deadline = ContinuousClock.now + .seconds(55)
                while owner.isRunning, (try? Data(contentsOf: output).isEmpty) != false, .now < deadline {
                    try await Task.sleep(for: .milliseconds(100))
                }
                let ready = try String(contentsOf: output, encoding: .utf8)
                try #require(ready.contains("ChatGPT on the Mac is ready"))
                let script = """
                    export CODEX_HOME="$HOME/\(profile)"
                    exec "$HOME/.local/bin/codex" --profile \(GuestOpenAIRoute.profileName) \\
                      exec --skip-git-repo-check --json "$1"
                    """
                let prompt = "Reply with AGENTVM, SHARED and LIVE joined with underscores. Use no tools."
                let request = ["exec", "--name", runtime.record.name, "--", "/bin/sh", "-ec", script, "proof", prompt]
                let reply = try await command(request, in: runtime.library, seconds: 120, step: "live routed inference")
                let (_, items) = try completedCodexTurn(reply)
                #expect(
                    items.contains {
                        $0["type"] as? String == "agent_message"
                            && ($0["text"] as? String)?.contains("AGENTVM_SHARED_LIVE") == true
                    })
                owner.interrupt()
            }
            #expect(result.status == SIGINT || result.status == 128 + SIGINT)
        }

        private func completedCodexTurn(_ response: Result) throws -> (String, [[String: Any]]) {
            let events: [[String: Any]] = response.text.split(whereSeparator: \.isNewline).compactMap { line in
                (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
            }
            let errors = events.filter { $0["type"] as? String == "error" }
                .compactMap { $0["message"] as? String }.joined(separator: "\n")
            try #require(response.status == 0, "\(response.diagnostics)\n\(errors.prefix(1000))")
            try #require(events.contains { $0["type"] as? String == "turn.completed" })
            let start = events.first { $0["type"] as? String == "thread.started" }
            let thread = try #require(start?["thread_id"] as? String)
            let items = events.filter { $0["type"] as? String == "item.completed" }
                .compactMap { $0["item"] as? [String: Any] }
            return (thread, items)
        }

        @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "openai-route"))
        func runsSharedOfflineCodexWithNativeClients() async throws {
            let registration = UUID()
            let profile = ".codex"
            let archive = checkout.appending(
                path: "agentvm/.build/openai-proof-installers/codex-package-aarch64-apple-darwin.tar.gz")
            try #require(FileManager.default.fileExists(atPath: archive.path), "Stage the full Codex release archive.")
            try await withOpenAIRouteProofVMs(["Shared"]) { runtimes, progress in
                let runtime = runtimes[0]
                let boot = try await startOpenAIRouteProofVM(runtime)
                let exec = ["exec", "--name", runtime.record.name, "--", "/bin/sh", "-ec"]
                progress.title = "Preparing the stock Codex package and isolated profile…"
                let installer = """
                    bin="$HOME/.local/bin"
                    standalone="$HOME/.codex/packages/standalone"
                    release="$standalone/releases/agentvm-shared-proof"
                    profile="$HOME/$1"
                    mkdir -p "$bin" "$standalone/releases" "$HOME/shared-alpha" "$HOME/shared-bravo" "$profile"
                    chmod 700 "$profile"
                    mkdir "$release"
                    tar -xzf - -C "$release"
                    test -f "$release/codex-package.json"
                    codesign --verify --strict \\
                      -R '=anchor apple generic and certificate leaf[subject.OU] = "2DC432GLL2"' "$release/bin/codex"
                    ln -s "$release" "$standalone/current"
                    ln -s "$standalone/current/bin/codex" "$bin/codex"
                    printf '%s\\n' '# keep this preference' 'model = "local-fixture-model"' \\
                      '[tui]' 'fullscreen_transcript = false' 'screen_reader_detection_done = true' \\
                      > "$profile/config.toml"
                    for folder in "$HOME" "$HOME/shared-alpha" "$HOME/shared-bravo"; do
                      printf '\\n[projects."%s"]\\ntrust_level = "trusted"\\n' "$folder" >> "$profile/config.toml"
                    done
                    printf '%s\\n' '{"OPENAI_API_KEY":"synthetic-native-account"}' > "$HOME/.codex/auth.json"
                    cp "$HOME/.codex/auth.json" "$HOME/expected-native-auth.json"
                    cp "$HOME/.codex/config.toml" "$HOME/expected-native-config.toml"
                    """
                let installed = try await command(
                    exec + [installer, "proof", profile], in: runtime.library,
                    input: Data(contentsOf: archive, options: .mappedIfSafe), seconds: 130)
                try #require(installed.status == 0, "\(installed.diagnostics)")
                let ordinary = try startOrdinaryCodexServer(runtime)
                defer { ordinary.stop() }
                try await ordinary.expect("ORDINARY_CODEX_READY")
                let stock = try await command(
                    exec + ["exec \"$HOME/.local/bin/codex\" debug models --bundled"], in: runtime.library)
                try #require(stock.status == 0, "\(stock.diagnostics)")
                let modelData = try #require(
                    (JSONSerialization.jsonObject(with: stock.output) as? [String: Any])?["models"] as? [[String: Any]])
                let entries = modelData.filter { $0["visibility"] as? String == "list" }.prefix(2)
                let models = entries.compactMap { $0["slug"] as? String }
                try #require(models.count == 2)
                let catalog = try JSONSerialization.data(withJSONObject: ["models": Array(entries)])
                let fixture = try SharedCodexResponses(registration: registration, models: models, catalog: catalog)
                let shell = """
                    export CODEX_HOME="$HOME/\(profile)"
                    export PATH="$HOME/.local/bin:$PATH"
                    export RUST_LOG=codex_tui=debug,codex_app_server_client=debug
                    cd "$HOME/$1"
                    shift
                    socket="unix://$HOME/\(GuestOpenAIRoute.sharedSocket)"
                    case "${1:-}" in
                      shared) shift; exec codex --remote "$socket" --cd "$PWD" "$@" ;;
                      shared-resume) shift; exec codex --remote "$socket" resume "$@" ;;
                    esac
                    exec codex "$@"
                    """
                let (first, oldAuth) = try await withSharedCodexConnection(
                    runtime, boot: boot, fixture: fixture
                ) { owner in
                    progress.title = "Running two stock Codex clients in the disconnected guest…"
                    let auth = try await sharedBrokerArguments(runtime)
                    let thread = try await verifySharedCodexClients(
                        runtime, owner: owner, fixture: fixture, shell: shell, firstModel: models[1])
                    return (thread, auth)
                }
                let ordinarySocket = ".codex/app-server-control/app-server-control.sock"
                let ordinaryView = try await queryCodexServer(runtime, socket: ordinarySocket, thread: first)
                let visible = try JSONDecoder().decode([String: String].self, from: ordinaryView)
                #expect(visible["id"] == first && visible["cwd"] == "shared-alpha")
                progress.title = "Reopening the service and resuming the saved Codex model…"
                try await withSharedCodexConnection(runtime, boot: boot, fixture: fixture) { _ in
                    let newAuth = try await sharedBrokerArguments(runtime)
                    #expect(newAuth.instance != oldAuth.instance)
                    let helper = "$HOME/Applications/AgentVM-Guest.app/Contents/MacOS/AgentVM-Guest"
                    let stale = try await command(
                        exec + [
                            "exec \"\(helper)\" \"$@\"", "proof", GuestOpenAIRoute.authArgument, newAuth.socket,
                            registration.uuidString, oldAuth.instance,
                        ], in: runtime.library)
                    #expect(stale.status != 0 && stale.output.count == 0)
                    let resumed = try ProofGuestTerminal(
                        command: checkout.appending(path: "agentctl"), library: runtime.library.root,
                        name: runtime.record.name,
                        arguments: [
                            "/bin/sh", "-ec", shell, "proof", "shared-alpha", "shared-resume", first,
                        ],
                        expectedExit: 0)
                    defer { resumed.stop() }
                    try await resumed.expect("OpenAI Codex")
                    try await submitCodexLine("PROOF_COLD_RESUME", to: resumed)
                    try await resumed.expect("AGENTVM_SHARED_OK", seconds: 40)
                    #expect(fixture.model(for: "PROOF_COLD_RESUME") == models[1])
                    try await submitCodexLine("/exit", to: resumed)
                    try await resumed.expect("PROOF_RESTORED_0")
                    try await resumed.awaitExit()
                }
                let verify = """
                    diff -u "$HOME/expected-native-config.toml" "$HOME/.codex/config.toml"
                    if ! cmp -s "$HOME/.codex/auth.json" "$HOME/expected-native-auth.json"; then
                      printf '%s\\n' 'Ordinary Codex sign-in changed.' >&2
                      exit 1
                    fi
                    grep -Fx '# keep this preference' "$HOME/\(profile)/config.toml"
                    grep -Fx 'fullscreen_transcript = false' "$HOME/\(profile)/config.toml"
                    """
                let saved = try await command(exec + [verify], in: runtime.library)
                #expect(saved.status == 0, "\(saved.text)\n\(saved.diagnostics)")
                #expect(runtime.status()?.id == boot.id && runtime.status()?.networkAttached == false)
            }
        }

        private func withSharedCodexConnection<T>(
            _ runtime: VMRuntime, boot: VMBoot, fixture: SharedCodexResponses,
            run: (Task<Int32, any Error>) async throws -> T
        ) async throws -> T {
            var ready = false
            var startupError: (any Error)?
            let owner = Task {
                do {
                    return try await VMGuestCodexClient.serve(
                        in: runtime, boot: boot, startInvocation: { _ in fixture.invocation }
                    ) { _ in ready = true }
                } catch {
                    startupError = error
                    throw error
                }
            }
            let result: Swift.Result<T, any Error>
            do {
                let deadline = ContinuousClock.now + .seconds(35)
                while !ready, startupError == nil, .now < deadline { try await Task.sleep(for: .milliseconds(100)) }
                if let startupError { throw startupError }
                try #require(ready, "The shared Codex service did not start.")
                result = .success(try await run(owner))
            } catch {
                result = .failure(error)
            }
            owner.cancel()
            _ = await owner.result
            return try result.get()
        }

        private func verifySharedCodexClients(
            _ runtime: VMRuntime, owner: Task<Int32, any Error>, fixture: SharedCodexResponses, shell: String,
            firstModel: String
        ) async throws -> String {
            func terminal(_ directory: String, arguments: [String]) throws -> ProofGuestTerminal {
                try ProofGuestTerminal(
                    command: checkout.appending(path: "agentctl"), library: runtime.library.root,
                    name: runtime.record.name,
                    arguments: ["/bin/sh", "-ec", shell, "proof", directory] + arguments, expectedExit: 0)
            }
            let shared = ["shared"]
            let alpha = try terminal("shared-alpha", arguments: shared + ["PROOF_ALPHA_TURN"])
            defer { alpha.stop() }
            try await alpha.expect("AGENTVM_SHARED_OK", seconds: 40)
            try await submitCodexLine("/model \(firstModel)", to: alpha)
            try await alpha.expect("Model changed to \(firstModel)")
            try await submitCodexLine("PROOF_ALPHA_SWITCH", to: alpha)
            try await fixture.waitFor("PROOF_ALPHA_SWITCH")
            try await submitCodexLine("!sleep 1; printf 'SHARED_%s\\n' SHELL_DONE", to: alpha)
            try await alpha.expect("SHARED_SHELL_DONE")
            try await alpha.expect("You ran")
            let bravo = try terminal("shared-bravo", arguments: shared + ["PROOF_BRAVO_HOLD"])
            defer { bravo.stop() }
            try await bravo.expect("PROOF_BRAVO_HOLD", seconds: 35)
            try await fixture.waitFor("PROOF_BRAVO_HOLD")
            let threads = try await loadedSharedThreads(runtime)
            if threads["shared-alpha"] == nil || threads["shared-bravo"] == nil {
                let log = "tail -n 50 \"$HOME/.codex/log/codex-tui.log\""
                let result = try await command(
                    ["exec", "--name", runtime.record.name, "--", "/bin/sh", "-ec", log], in: runtime.library)
                let dirs = threads.keys.sorted()
                throw AgentVMError("Expected two loaded directories; got \(dirs).\n\(result.diagnostics.suffix(3000))")
            }
            let alphaIDs = try #require(threads["shared-alpha"])
            let bravoIDs = try #require(threads["shared-bravo"])
            try #require(Set(alphaIDs).isDisjoint(with: bravoIDs))
            try await submitCodexLine("/exit", to: alpha)
            try await alpha.expect("PROOF_RESTORED_0")
            try await alpha.awaitExit()
            fixture.releaseBravo = true
            try await bravo.expect("AGENTVM_SHARED_OK", seconds: 40)
            try await submitCodexLine("/exit", to: bravo)
            try await bravo.expect("PROOF_RESTORED_0")
            try await bravo.awaitExit()
            let profile = ["--profile", GuestOpenAIRoute.profileName]
            let local = try terminal("shared-bravo", arguments: profile + ["PROOF_PROFILE_TUI"])
            defer { local.stop() }
            try await local.expect("AGENTVM_SHARED_OK", seconds: 40)
            try await submitCodexLine("/exit", to: local)
            try await local.expect("PROOF_RESTORED_0")
            try await local.awaitExit()

            let exec = ["exec", "--name", runtime.record.name, "--", "/bin/sh", "-ec", shell, "proof", "shared-alpha"]
            let args = profile + ["exec", "--cd", "../shared-bravo", "--skip-git-repo-check", "--json"]
            let direct = try await command(
                exec + args + ["PROOF_NATIVE_EXEC"], in: runtime.library, seconds: 40, step: "native exec")
            let (thread, _) = try completedCodexTurn(direct)
            let inspect = """
                file=$(/usr/bin/find "$HOME/.codex/sessions" \\
                  -name "*$1*.jsonl" -print)
                head -n 1 "$file"
                """
            let record = try await command(
                ["exec", "--name", runtime.record.name, "--", "/bin/sh", "-ec", inspect, "proof", thread],
                in: runtime.library)
            let meta = try #require(JSONSerialization.jsonObject(with: record.output) as? [String: Any])
            let directory = (meta["payload"] as? [String: Any])?["cwd"] as? String
            #expect(directory?.hasSuffix("/shared-bravo") == true)
            let first = try await savedSharedThread(runtime, activeIDs: alphaIDs)
            let interrupted = try await command(
                exec + args + ["PROOF_REVOKE_IN_FLIGHT"], in: runtime.library, seconds: 40, step: "revoking native exec"
            ) { _, _ in
                try await fixture.waitFor("PROOF_REVOKE_IN_FLIGHT")
                owner.cancel()
                _ = await owner.result
            }
            #expect(interrupted.status != 0)
            try await fixture.waitForCancellation()
            let revoked = try await command(
                exec + args + ["PROOF_REVOKED"], in: runtime.library, seconds: 30, step: "exec after revocation")
            #expect(revoked.status != 0 && fixture.model(for: "PROOF_REVOKED") == nil)
            return first
        }

        private func submitCodexLine(_ line: String, to terminal: ProofGuestTerminal) async throws {
            try terminal.write(Array(line.utf8))
            try await Task.sleep(for: .milliseconds(400))
            try terminal.write([13])
        }

        private func startOrdinaryCodexServer(_ runtime: VMRuntime) throws -> ProofGuestTerminal {
            let script = """
                export CODEX_HOME="$HOME/.codex"
                export CODEX_INTERNAL_APP_SERVER_REMOTE_CONTROL_DISABLED=1
                "$HOME/.local/bin/codex" app-server --listen unix:// &
                app_server=$!
                trap 'kill "$app_server" 2>/dev/null || true' EXIT
                while [ ! -S "$CODEX_HOME/app-server-control/app-server-control.sock" ]; do
                  kill -0 "$app_server" || exit 1
                  sleep 0.1
                done
                printf '%s\\n' ORDINARY_CODEX_READY
                wait "$app_server"
                """
            return try ProofGuestTerminal(
                command: checkout.appending(path: "agentctl"), library: runtime.library.root,
                name: runtime.record.name,
                arguments: ["/bin/sh", "-ec", script], expectedExit: 0)
        }

        private func sharedBrokerArguments(_ runtime: VMRuntime) async throws
            -> (socket: String, instance: String)
        {
            let read = "cat \"$HOME/.codex/\(GuestOpenAIRoute.profileFile)\""
            let result = try await command(
                ["exec", "--name", runtime.record.name, "--", "/bin/sh", "-ec", read], in: runtime.library)
            try #require(result.status == 0, "\(result.diagnostics)")
            let expression = try NSRegularExpression(
                pattern: #""--openai-route-auth"\s*,\s*"([^"]+)"\s*,\s*"[A-Fa-f0-9-]{36}"\s*,\s*"([A-Fa-f0-9-]{36})""#)
            let text = result.text as NSString
            let range = NSRange(location: 0, length: text.length)
            let match = try #require(expression.firstMatch(in: result.text, range: range))
            return (text.substring(with: match.range(at: 1)), text.substring(with: match.range(at: 2)))
        }

        private func savedSharedThread(_ runtime: VMRuntime, activeIDs: [String]) async throws
            -> String
        {
            let search = """
                root="$HOME/.codex/sessions"
                /usr/bin/find "$root" -name '*.jsonl' -exec /usr/bin/grep -lF 'PROOF_ALPHA_SWITCH' {} +
                """
            let exec = ["exec", "--name", runtime.record.name, "--", "/bin/sh", "-ec"]
            let rollouts = try await command(exec + [search], in: runtime.library, step: "reading saved TUI history")
            let id = try #require(activeIDs.first { rollouts.text.contains($0) }, "Active IDs: \(activeIDs)")
            return id
        }

        private func loadedSharedThreads(_ runtime: VMRuntime) async throws -> [String: [String]] {
            let data = try await queryCodexServer(runtime, socket: GuestOpenAIRoute.sharedSocket)
            return try JSONDecoder().decode([String: [String]].self, from: data)
        }

        private func queryCodexServer(
            _ runtime: VMRuntime, socket: String, thread: String? = nil
        ) async throws -> Data {
            let source = """
                require 'json'
                require 'socket'
                require 'securerandom'
                path = File.realpath(ARGV.fetch(0))
                socket = UNIXSocket.new(path)
                socket.write("GET / HTTP/1.1\\r\\nHost: localhost\\r\\nConnection: Upgrade\\r\\n" +
                             "Upgrade: websocket\\r\\nSec-WebSocket-Version: 13\\r\\n" +
                             "Sec-WebSocket-Key: #{[SecureRandom.random_bytes(16)].pack('m0')}\\r\\n\\r\\n")
                raise 'Socket did not upgrade' unless socket.gets.include?(' 101 ')
                while (line = socket.gets) && line != "\\r\\n"; end
                def send_frame(socket, object)
                  bytes = JSON.generate(object).bytes
                  mask = SecureRandom.random_bytes(4).bytes
                  header = if bytes.length < 126
                    [129, 128 + bytes.length].pack('CC')
                  else
                    [129, 254, bytes.length].pack('CCn')
                  end
                  encoded = bytes.each_with_index.map { |byte, index| byte ^ mask[index % 4] }
                  socket.write(header + mask.pack('C*') + encoded.pack('C*'))
                end
                def call(socket, id, method, params)
                  send_frame(socket, id: id, method: method, params: params)
                  loop do
                    flag, length = socket.read(2).unpack('CC')
                    length = socket.read(2).unpack1('n') if length == 126
                    length = socket.read(8).unpack1('Q>') if length == 127
                    raise 'Unexpected websocket frame' unless flag == 129
                    result = JSON.parse(socket.read(length))
                    return result.fetch('result') if result['id'] == id
                  end
                end
                call(socket, 1, 'initialize', clientInfo: { name: 'shared-codex-proof', version: '1' })
                send_frame(socket, method: 'initialized')
                if ARGV[1]
                  specific = call(socket, 2, 'thread/read', threadId: ARGV[1]).fetch('thread')
                  puts JSON.generate('id' => specific.fetch('id'), 'cwd' => File.basename(specific.fetch('cwd')))
                  exit
                end
                threads = call(socket, 2, 'thread/loaded/list', {}).fetch('data')
                loaded = threads.each_with_index.map do |id, index|
                  thread = call(socket, index + 3, 'thread/read', threadId: id).fetch('thread')
                  [File.basename(thread.fetch('cwd')), id]
                end
                puts JSON.generate(loaded.group_by(&:first).transform_values { |threads| threads.map(&:last) })
                """
            let script = "socket=\"$HOME/$1\"; shift; exec /usr/bin/ruby - \"$socket\" \"$@\""
            let arguments = ["exec", "--name", runtime.record.name, "--", "/bin/sh", "-ec", script, "proof", socket]
            let probe = try await command(
                arguments + (thread.map { [$0] } ?? []),
                in: runtime.library, input: Data(source.utf8), step: "reading the shared server’s loaded threads")
            try #require(probe.status == 0, "\(probe.diagnostics)")
            return probe.output
        }

        @MainActor
        private final class SharedCodexResponses {
            let registration: UUID
            let models: [String]
            let catalog: Data
            let lease: VMChatGPTLock
            let http: URLSession
            private var prompts: [String: String] = [:]
            private var cancelled = false
            var releaseBravo = false

            init(registration: UUID, models: [String], catalog: Data) throws {
                self.registration = registration
                self.models = models
                self.catalog = catalog
                lease = try VMChatGPTLock("proof-\(registration)", shared: true)
                let configuration = URLSessionConfiguration.ephemeral
                configuration.protocolClasses = [SharedCodexResponse.self]
                http = URLSession(configuration: configuration)
            }

            var invocation: VMChatGPTCommand.Invocation {
                .init(registration: registration, model: models[0], catalog: catalog, lease: lease) { [self] body in
                    let payload = try VMChatGPTRequest.encode(body, allowedModels: Set(models))
                    let checked = try #require(payload, "The production filter rejected a stock Codex request.")
                    let request = try #require(JSONSerialization.jsonObject(with: checked) as? [String: Any])
                    let model = try #require(request["model"] as? String)
                    try #require(models.contains(model))
                    let input = request["input"] as? [[String: Any]]
                    let user = input?.last { $0["role"] as? String == "user" }
                    let content = user?["content"] as? [[String: Any]]
                    let prompt = content?.compactMap { $0["text"] as? String }.joined() ?? ""
                    prompts[prompt] = model
                    if prompt == "PROOF_BRAVO_HOLD" {
                        while !releaseBravo { try await Task.sleep(for: .milliseconds(100)) }
                    }
                    if prompt == "PROOF_REVOKE_IN_FLIGHT" {
                        do { try await Task.sleep(for: .seconds(30)) } catch {
                            cancelled = true
                            throw error
                        }
                    }
                    let url = URL(string: "https://example.invalid/responses")!
                    let (bytes, response) = try await http.bytes(from: url)
                    return try (bytes, #require(response as? HTTPURLResponse))
                }
            }

            func model(for prompt: String) -> String? { prompts[prompt] }

            func waitFor(_ prompt: String) async throws {
                let deadline = ContinuousClock.now + .seconds(35)
                while prompts[prompt] == nil, .now < deadline { try await Task.sleep(for: .milliseconds(100)) }
                try #require(prompts[prompt] != nil, "Codex did not send \(prompt).")
            }

            func waitForCancellation() async throws {
                let deadline = ContinuousClock.now + .seconds(5)
                while !cancelled, .now < deadline { try await Task.sleep(for: .milliseconds(100)) }
                try #require(cancelled, "The Mac did not cancel the pending request when the route ended.")
            }
        }

        private final class SharedCodexResponse: URLProtocol, @unchecked Sendable {
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

            override func startLoading() {
                let headers = ["Content-Type": "text/event-stream"]
                guard let url = request.url,
                    let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)
                else { return }
                let message = #"{"type":"output_text","text":"AGENTVM_SHARED_OK","annotations":[]}"#
                let item = """
                    {"id":"msg_fixture","type":"message","role":"assistant","status":"completed","content":[\(message)]}
                    """
                let responseID = #""id":"resp_fixture""#
                let delta = #"{"output_index":0,"content_index":0,"item_id":"msg_fixture","delta":"AGENTVM_SHARED_OK"}"#
                let open = """
                    {"id":"msg_fixture","type":"message","role":"assistant","status":"in_progress","content":[]}
                    """
                let totals = #""input_tokens":1,"output_tokens":1,"total_tokens":2"#
                let details = """
                    "input_tokens_details":{"cached_tokens":0},"output_tokens_details":{"reasoning_tokens":0}
                    """
                let usage = "{\(totals),\(details)}"
                let created = #"{"response":{\#(responseID),"status":"in_progress","output":[]}}"#
                let completed = """
                    {"response":{\(responseID),"status":"completed","output":[\(item)],"usage":\(usage)}}
                    """
                let events: [(String, String)] = [
                    ("response.created", created),
                    ("response.output_item.added", #"{"output_index":0,"item":\#(open)}"#),
                    ("response.output_text.delta", delta),
                    ("response.output_item.done", #"{"output_index":0,"item":\#(item)}"#),
                    ("response.completed", completed),
                ]
                let frames = events.map { name, value in
                    "event: \(name)\ndata: {\"type\":\"\(name)\",\(value.dropFirst())\n\n"
                }.joined()
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data(frames.utf8))
                client?.urlProtocolDidFinishLoading(self)
            }

            override func stopLoading() {}
        }

        @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "openai-route"))
        func runsForegroundCodexThroughTheOfflineGatewayWithSyntheticInference() async throws {
            try await withOpenAIRouteProofVMs(["Selected"]) { runtimes, progress in
                let runtime = runtimes[0]
                let boot = try await startOpenAIRouteProofVM(runtime)
                progress.title = "Checking the foreground Codex route with synthetic inference…"
                let registration = UUID()
                let profilePath = ".codex"
                let codex = """
                    #!/bin/sh
                    set -eu
                    test "$CODEX_HOME" = "$HOME/\(profilePath)"
                    test -z "${AGENTVM_CODEX_CAPABILITY+x}"
                    settings=
                    while [ "$1" = -c ]; do
                      settings=$(printf '%s\\n%s' "$settings" "$2")
                      shift 2
                    done
                    printf '%s\\n' "$settings" | /usr/bin/grep -Fxq 'features.daemon_auto_start=false'
                    modelURL=$(printf '%s\\n' "$settings" | /usr/bin/awk -F '"' \\
                      '{for(i=1;i<NF;i++) if ($i ~ /base_url=$/) print $(i+1)}')
                    auth=$(printf '%s\\n' "$settings" | /usr/bin/awk -F '"' \\
                      '{for(i=3;i<NF;i++) if ($i == "--openai-route-auth") print $(i-2),$i,$(i+2),$(i+4),$(i+6)}')
                    test -n "$auth"
                    token=$($auth)
                    test -n "$token"
                    processes=$(/bin/ps eww -p "$$" -p "$PPID")
                    case "$processes" in
                      *"$token"*|*AGENTVM_CODEX_CAPABILITY=*|*--legacy-environment*) exit 1 ;;
                    esac
                    daemon_flags=0
                    for argument in "$@"; do
                      case "$argument" in
                        --no-daemon) daemon_flags=$((daemon_flags + 1)) ;;
                      esac
                    done
                    test "$daemon_flags" = 1
                    test -n "$modelURL"
                    /usr/bin/grep -Fxq 'fullscreen_transcript = false' "$CODEX_HOME/config.toml"
                    if [ -t 0 ]; then
                      printf 'PROOF_CODEX_TTY_READY\\n'
                      IFS= read -r line
                      test "$line" = 'agentvm-pty-probe'
                    fi
                    for model in proof-model second-proof-model; do
                      body=$(printf '{"model":"%s","stream":true,"input":[]}' "$model")
                      response=$(printf 'Authorization: Bearer %s\\n' "$token" | \\
                        /usr/bin/curl --fail --silent --show-error --max-time 20 \\
                        -H @- -H 'Content-Type: application/json' \\
                        --data "$body" "$modelURL/responses")
                      printf '%s\\n' "$response" | /usr/bin/grep -q 'response.completed'
                    done
                    status=$(printf 'Authorization: Bearer %s\\n' "$token" | \\
                      /usr/bin/curl --silent --show-error --max-time 20 -o /dev/null -w '%{http_code}' \\
                      -H @- -H 'Content-Type: application/json' \\
                      --data '{"model":"unlisted-proof-model","stream":true,"input":[]}' "$modelURL/responses")
                    test "$status" = 400
                    printf '%s\\n' 'Offline Codex route complete' > "$HOME/agentvm-route-proof.txt"
                    """
                let install = """
                    profile="$HOME/\(profilePath)"
                    mkdir -p "$HOME/.local/bin" "$profile"
                    cat > "$HOME/.local/bin/codex"
                    chmod 700 "$HOME/.local/bin/codex"
                    printf '%s\\n' '[tui]' 'fullscreen_transcript = false' > "$profile/config.toml"
                    echo preserved > "$profile/\(GuestOpenAIRoute.profileFile)"
                    """
                let exec = ["exec", "--name", runtime.record.name, "--", "/bin/sh", "-ec"]
                let staged = try await command(exec + [install], in: runtime.library, input: Data(codex.utf8))
                try #require(staged.status == 0, "\(staged.diagnostics)")
                let configuration = URLSessionConfiguration.ephemeral
                configuration.protocolClasses = [SyntheticOpenAIResponse.self]
                let session = URLSession(configuration: configuration)
                defer { session.invalidateAndCancel() }
                let lease = try VMChatGPTLock("proof-\(UUID().uuidString)", shared: true)
                let catalog = Data(#"{"models":[{"slug":"proof-model"},{"slug":"second-proof-model"}]}"#.utf8)
                let invocation = VMChatGPTCommand.Invocation(
                    registration: registration, model: "proof-model", catalog: catalog, lease: lease
                ) { body in
                    let allowed: Set<String> = ["proof-model", "second-proof-model"]
                    guard (try? VMChatGPTRequest.encode(body, allowedModels: allowed)) != nil else {
                        throw VMChatGPTHTTP.Failure(message: "Unlisted synthetic model.", status: 400, code: nil)
                    }
                    let url = URL(string: "https://example.invalid/responses")!
                    let (bytes, response) = try await session.bytes(for: URLRequest(url: url))
                    return (bytes, try #require(response as? HTTPURLResponse))
                }
                let status = try await VMGuestCodexClient.run(["--online"], in: runtime, boot: boot) { _ in invocation }
                #expect(status == 0)
                let sentinel = try await command(
                    exec + [
                        """
                        test ! -e "$HOME/.codex/auth.json"
                        test "$(cat "$HOME/.codex/\(GuestOpenAIRoute.profileFile)")" = preserved
                        cat "$HOME/agentvm-route-proof.txt"
                        """
                    ],
                    in: runtime.library)
                #expect(sentinel.status == 0 && sentinel.text == "Offline Codex route complete\n")
                try await verifyOpenAIRouteTTY(runtime, boot: boot, invocation: invocation)
                #expect(runtime.status()?.id == boot.id && runtime.status()?.networkAttached == false)
            }
        }

        private func verifyOpenAIRouteTTY(
            _ runtime: VMRuntime, boot: VMBoot, invocation: VMChatGPTCommand.Invocation
        ) async throws {
            let gateway = try VMOpenAIGateway(invocation: invocation)
            do {
                try await gateway.start()
                let (route, manifest) = try await connectForegroundProofRoute(
                    runtime, boot: boot, grant: gateway.grant, invocation: invocation)
                defer { route.revoke() }
                let arguments = foregroundProofArguments(manifest) + ["--no-daemon"]
                let terminal = try ProofGuestTerminal(
                    command: checkout.appending(path: "agentctl"), library: runtime.library.root,
                    name: runtime.record.name, arguments: arguments, expectedExit: 0)
                defer { terminal.stop() }
                try await terminal.expect("PROOF_CODEX_TTY_READY")
                try terminal.write(Array("agentvm-pty-probe\n".utf8))
                try await terminal.expect("PROOF_RESTORED_0")
                try await terminal.awaitExit()
                route.revoke()
                try await waitForRemovedForegroundManifest(manifest, in: runtime)
                let exec = ["exec", "--name", runtime.record.name, "--"]
                let expired = try await command(exec + arguments, in: runtime.library)
                #expect(expired.status == 1 && expired.output.isEmpty, "\(expired.diagnostics)")
            } catch {
                await gateway.stop()
                throw error
            }
            await gateway.stop()
        }

        @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "openai-route"))
        func streamsSyntheticResponsesOnlyToTheSelectedOfflineBoot() async throws {
            try await withOpenAIRouteProofVMs(["Selected"]) { runtimes, progress in
                progress.title = "Verifying the route on the disconnected VM…"
                try await verifyOpenAIRoute(runtimes[0])
            }
        }

        @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "openai-route"))
        func revokesTheProductionRouteAndDeniesOtherOfflineVMs() async throws {
            try await withOpenAIRouteProofVMs(["Selected", "Other"]) { runtimes, progress in
                progress.title = "Checking the production route across two disconnected VMs…"
                let selected = runtimes[0]
                let other = runtimes[1]
                let first = try await startOpenAIRouteProofVM(selected)
                let second = try await startOpenAIRouteProofVM(other)
                #expect(first.id != second.id)
                let install =
                    "mkdir -p \"$HOME/.local/bin\" && cat > \"$HOME/.local/bin/codex\" "
                    + "&& chmod 700 \"$HOME/.local/bin/codex\""
                let codex = Data("#!/bin/sh\nprintf 'CATALOG_READY\\n'\n".utf8)
                for vm in runtimes {
                    let setup = ["exec", "--name", vm.record.name, "--", "/bin/sh", "-ec", install]
                    let result = try await command(setup, in: vm.library, input: codex)
                    try #require(result.status == 0, "\(result.diagnostics)")
                }
                let lease = try VMChatGPTLock("proof-\(UUID().uuidString)", shared: true)
                let catalog = Data("{\"models\":[{\"slug\":\"proof-model\"}]}".utf8)
                let invocation = VMChatGPTCommand.Invocation(
                    registration: UUID(), model: "proof-model", catalog: catalog, lease: lease
                ) { _ in
                    throw AgentVMError("Unexpected inference request in the isolation proof.")
                }
                let gateway = try VMOpenAIGateway(invocation: invocation)
                do {
                    try await gateway.start()
                    let (route, manifest) = try await connectForegroundProofRoute(
                        selected, boot: first, grant: gateway.grant, invocation: invocation)
                    defer { route.revoke() }
                    let args = ["--"] + foregroundProofArguments(manifest)
                    let wrong = try await command(["exec", "--name", other.record.name] + args, in: other.library)
                    #expect(wrong.status == 1 && wrong.output.isEmpty, "\(wrong.diagnostics)")
                    let selectedExec = ["exec", "--name", selected.record.name] + args
                    let right = try await command(selectedExec, in: selected.library)
                    #expect(right.status == 0 && right.text == "CATALOG_READY\n", "\(right.diagnostics)")
                    route.revoke()
                    try await waitForRemovedForegroundManifest(manifest, in: selected)
                    let expired = try await command(selectedExec, in: selected.library)
                    #expect(expired.status == 1 && expired.output.isEmpty, "\(expired.diagnostics)")
                    #expect(selected.status()?.id == first.id && selected.status()?.networkAttached == false)
                    #expect(other.status()?.id == second.id && other.status()?.networkAttached == false)
                } catch {
                    await gateway.stop()
                    throw error
                }
                await gateway.stop()
            }
        }

        private func connectForegroundProofRoute(
            _ runtime: VMRuntime, boot: VMBoot, grant: GuestOpenAIRoute.Grant, invocation: VMChatGPTCommand.Invocation
        ) async throws -> (VMGuestCommandClient.RouteLifetime, String) {
            let selection = VMGuestCommandLocal.Selection(
                version: GuestExecWire.version, vm: runtime.record.id, boot: boot.id, openAIRoute: grant,
                sharedOpenAIRegistration: invocation.registration, foregroundOpenAIModel: invocation.model)
            let (descriptor, reply) = try await connectProofRoute(runtime, selecting: selection)
            guard reply == .ready, let route = VMGuestCommandClient.RouteLifetime(descriptor: descriptor) else {
                close(descriptor)
                throw AgentVMError("The proof runner declined foreground route access.")
            }
            guard case .foregroundReady(let manifest) = await route.sharedReply() else {
                throw AgentVMError("The proof guest did not start the foreground route.")
            }
            return (route, manifest)
        }

        private func foregroundProofArguments(_ manifest: String) -> [String] {
            let helper = "exec \"$HOME/Applications/AgentVM-Guest.app/Contents/MacOS/AgentVM-Guest\" \"$@\""
            return ["/bin/sh", "-c", helper, "proof", GuestOpenAIRoute.launchArgument, manifest]
        }

        private func waitForRemovedForegroundManifest(_ manifest: String, in runtime: VMRuntime) async throws {
            let wait = """
                for attempt in 1 2 3 4 5 6 7 8 9 10; do
                  test -e "$1" || exit 0
                  sleep 0.1
                done
                exit 1
                """
            let arguments = ["exec", "--name", runtime.record.name, "--", "/bin/sh", "-c", wait, "proof", manifest]
            let result = try await command(arguments, in: runtime.library)
            try #require(result.status == 0, "\(result.diagnostics)")
        }

        private func withOpenAIRouteProofVMs(
            _ names: [String], run: ([VMRuntime], RestoreProofProgress) async throws -> Void
        ) async throws {
            let seed = try AssistedRestoreCheckpoint()
            defer { seed.operationLock.release() }
            try discardFailedDonor(in: seed, workspace: .openAIRoute)
            let account = VMGuestAccount(
                fullName: "OpenAI Route Proof", username: "execproof", installGuestAutomatically: true)
            let (work, leases) = try await seed.workingCopy(for: .openAIRoute, guestAccount: account)
            defer { for lease in leases.reversed() { lease.release() } }
            let checkpoint = try #require(try work.reservation())
            let prepared = try #require(try work.preparedVM(matching: checkpoint))
            let library = work.library
            let sourceRuntime = VMRuntime(library: library, record: prepared)
            let progress = RestoreProofProgress()
            progress.title = "Preparing disposable offline guests…"
            progress.show()
            defer { progress.close() }
            _ = try await VMGuestSetupCoordinator(runtime: sourceRuntime).runAutomaticSetup(
                password: UUID().uuidString + "aA7!", until: .retired
            ) { phase in
                progress.title = phase.rawValue
            }
            let source = try useRetiredDonor(sourceRuntime, work: work, matching: checkpoint)
            let base = try VMBaseStore(library: library).save(
                source: source, name: "AgentVM Proof — OpenAI Route Base")
            var records = [source]
            do {
                for suffix in names {
                    var options = VMCloneOptions(base: base)
                    options.name = "AgentVM Proof — OpenAI Route \(suffix)"
                    options.guestCommandsOnStart = true
                    let record = try await VMCloneStore(library: library).createVM(from: base, options: options)
                    records.append(record)
                }
                try await run(records.dropFirst().map { VMRuntime(library: library, record: $0) }, progress)
            } catch {
                try await retireRouteFixtures(records, base: base, work: work, checkpoint: checkpoint)
                throw error
            }
            try await retireRouteFixtures(records, base: base, work: work, checkpoint: checkpoint)
        }

        private func retireRouteFixtures(
            _ records: [VMRecord], base: VMBaseRevision, work: AssistedRestoreCheckpoint,
            checkpoint: AssistedRestoreCheckpoint.Record
        ) async throws {
            for record in records.dropFirst() {
                try await retireUnavailableGuest(VMRuntime(library: work.library, record: record))
            }
            try work.removeCloneWorkspace(
                matching: checkpoint, records: records, revisions: [base], workspace: .openAIRoute)
        }

        private func startOpenAIRouteProofVM(_ runtime: VMRuntime) async throws -> VMBoot {
            let boot = try await runtime.start(showConsole: false, offline: true)
            try await VMGuestCommandClient.wait(for: runtime, boot: boot, seconds: 85)
            let ready = try #require(runtime.status())
            try #require(ready.id == boot.id && ready.networkAttached == false && ready.consoleVisible == false)
            return ready
        }

        private func verifyOpenAIRoute(_ selected: VMRuntime) async throws {
            let first = try await startOpenAIRouteProofVM(selected)
            let grant = UUID()
            let denied = try await requestProofRoute(selected, grant: grant)
            #expect(denied.status != 0 && denied.output.isEmpty)
            let wrongSelection = VMGuestCommandLocal.Selection(
                version: GuestExecWire.version, vm: UUID(), boot: first.id, openAIRouteProof: grant)
            let (wrongPeer, wrongReply) = try await connectProofRoute(selected, selecting: wrongSelection)
            close(wrongPeer)
            #expect(wrongReply == .wrongVM)
            let descriptor = try await openProofRoute(selected, boot: first, grant: grant)
            defer { close(descriptor) }
            let wrongToken = try await requestProofRoute(selected, grant: UUID())
            #expect(wrongToken.status == 3 && wrongToken.diagnostics == "HTTP 403\n")
            let wrongMethod = try await requestProofRoute(selected, grant: grant, method: "GET")
            #expect(wrongMethod.status == 3 && wrongMethod.diagnostics == "HTTP 405\n")
            let wrongPath = try await requestProofRoute(selected, grant: grant, path: "/v1/other")
            #expect(wrongPath.status == 3 && wrongPath.diagnostics == "HTTP 404\n")
            let complete = try await requestProofRoute(selected, grant: grant)
            #expect(complete.status == 0)
            #expect(complete.output == GuestOpenAIRouteProofWire.begin + GuestOpenAIRouteProofWire.completed)

            let cancelled = try await requestProofRoute(selected, grant: grant, hold: true) { _, output in
                try await waitForOutput(at: output)
                GuestExecWire.stop(descriptor)
            }
            #expect(cancelled.status == 4 && cancelled.output == GuestOpenAIRouteProofWire.begin)
            let expired = try await requestProofRoute(selected, grant: grant)
            #expect(expired.status != 0 && expired.output.isEmpty)
            try #require(selected.status()?.id == first.id && selected.status()?.networkAttached == false)

            let fresh = UUID()
            let replacement = try await openProofRoute(selected, boot: first, grant: fresh)
            defer { close(replacement) }
            let stale = try await requestProofRoute(selected, grant: grant)
            #expect(stale.status == 3 && stale.diagnostics == "HTTP 403\n")
            let restored = try await requestProofRoute(selected, grant: fresh)
            #expect(restored.status == 0 && restored.output == complete.output)
            let clean = try await command(
                ["exec", "--name", selected.record.name, "--", "/bin/sh", "-c", "test ! -e \"$HOME/.codex\""],
                in: selected.library)
            #expect(clean.status == 0)
            let stopped = try await requestProofRoute(selected, grant: fresh, hold: true) { _, output in
                try await waitForOutput(at: output)
                try selected.request(.stop, boot: first)
            }
            // VM shutdown also closes the exec transport, so the guest may have no chance to return its exit code.
            #expect(stopped.status != 0)
            #expect(stopped.output == GuestOpenAIRouteProofWire.begin)
        }

        private func openProofRoute(_ runtime: VMRuntime, boot: VMBoot, grant: UUID) async throws -> Int32 {
            let selected = VMGuestCommandLocal.Selection(
                version: GuestExecWire.version, vm: runtime.record.id, boot: boot.id, openAIRouteProof: grant)
            let (descriptor, reply) = try await connectProofRoute(runtime, selecting: selected)
            guard reply == .ready else {
                close(descriptor)
                throw AgentVMError("The offline proof runner declined route access.")
            }
            return descriptor
        }

        private func connectProofRoute(
            _ runtime: VMRuntime, selecting selection: VMGuestCommandLocal.Selection
        ) async throws -> (Int32, VMGuestCommandLocal.Reply) {
            let path = try #require(runtime.status()?.guestCommandSocket)
            let response = await GuestSocketIO.perform {
                Swift.Result {
                    try VMGuestCommandLocal.connect(path: path, selecting: selection, deadline: .now + .seconds(4))
                }
            }
            return try response.get()
        }

        private func requestProofRoute(
            _ runtime: VMRuntime, grant: UUID, method: String = "POST", path: String = "/v1/responses",
            hold: Bool = false, during: ((Process, URL) async throws -> Void)? = nil
        ) async throws -> Result {
            let helper = "exec \"$HOME/Applications/AgentVM-Guest.app/Contents/MacOS/AgentVM-Guest\" \"$@\""
            let args = [
                "exec", "--name", runtime.record.name, "--", "/bin/sh", "-c", helper, "proof", "--openai-route-proof",
                grant.uuidString, method, path,
            ]
            return try await command(args + (hold ? ["hold"] : []), in: runtime.library, during: during)
        }
    }

    private final class SyntheticOpenAIResponse: URLProtocol, @unchecked Sendable {
        override class func canInit(with request: URLRequest) -> Bool { true }

        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let headers = ["Content-Type": "text/event-stream"]
            let response = request.url.flatMap { url in
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)
            }
            guard let response else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: GuestOpenAIRouteProofWire.begin + GuestOpenAIRouteProofWire.completed)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }
#endif
