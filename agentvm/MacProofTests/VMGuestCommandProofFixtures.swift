import Darwin
import Foundation
import Testing

@testable import AgentVM

extension VMGuestCommandProofTests {
    var checkout: URL {
        URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    func useRetiredDonor(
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

    func discardFailedDonor(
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

    func waitForOutput(at path: URL) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while (try? Data(contentsOf: path).isEmpty) != false, .now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(!(try Data(contentsOf: path)).isEmpty)
    }

    func retireUnavailableGuest(_ runtime: VMRuntime) async throws {
        guard let boot = runtime.status() else { return }
        try runtime.request(.stop, boot: boot)
        let deadline = ContinuousClock.now + .seconds(35)
        while VMFileLock.isHeld(at: runtime.lock), .now < deadline {
            if runtime.status()?.shutdown == .forceAvailable { try runtime.request(.forceStop, boot: boot) }
            try await Task.sleep(for: .milliseconds(150))
        }
        try #require(!VMFileLock.isHeld(at: runtime.lock), "The disposable Guest readiness VM is still running.")
    }

    struct Result {
        let status: Int32
        let output: Data
        let errorOutput: Data

        var text: String { String(decoding: output, as: UTF8.self) }
        var diagnostics: String { String(decoding: errorOutput, as: UTF8.self) }
    }

    enum OutputHold {
        case readAfter(Duration)
        case cancelAfter(Duration)
    }

    func command(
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
        func withOpenAIRouteProofVMs(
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

        func startOpenAIRouteProofVM(_ runtime: VMRuntime) async throws -> VMBoot {
            let boot = try await runtime.start(showConsole: false, offline: true)
            try await VMGuestCommandClient.wait(for: runtime, boot: boot, seconds: 85)
            let ready = try #require(runtime.status())
            try #require(ready.id == boot.id && ready.networkAttached == false && ready.consoleVisible == false)
            return ready
        }

        func completedCodexTurn(_ response: Result) throws -> (String, [[String: Any]]) {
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
    }
#endif
