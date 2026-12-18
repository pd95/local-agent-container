import AppKit
import Darwin
import Foundation
import SwiftUI
import Testing

@testable import AgentVM

@MainActor
struct RestoreTests {
    @Test func rejectsInvalidSettingsBeforeCreatingTheLibrary() async throws {
        let library = VMLibrary(root: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
        guard let executable = Bundle.main.executableURL else {
            throw AgentVMError("Could not locate the AgentVM executable under test.")
        }
        let command = Process()
        command.executableURL = executable
        command.arguments = ["--command", "create"]
        command.environment = ["AGENTVM_STATE_DIR": library.root.path]
        command.standardError = Pipe()
        try command.run()
        try await waitForExit(command, seconds: 5)
        #expect(command.terminationStatus != 0)
        #expect(!FileManager.default.fileExists(atPath: library.root.path))
    }

    @Test func keepsAnInterruptedRestoreOutOfTheVMList() throws {
        try withLibrary { library in
            let attempt = try library.begin(VMCreation())
            #expect(try library.records().isEmpty)
            #expect(try library.attempts().first?.status == .failed)
            try library.discard(attempt.id)
            #expect(try library.attempts().isEmpty)
        }
    }

    @Test func preventsAnExistingNameFromBeingReplaced() throws {
        try withLibrary { library in
            let original = try library.begin(VMCreation())
            let contender = try library.begin(VMCreation())
            let firstStage = try stage(original, in: library)
            let secondStage = try stage(contender, in: library)
            let published = try library.publish(record(original, name: "Test VM"), from: firstStage)
            #expect(throws: AgentVMError.self) {
                try library.publish(record(contender, name: "TEST VM"), from: secondStage)
            }
            #expect(try library.records() == [published])
            #expect(FileManager.default.fileExists(atPath: secondStage.path))
        }
    }

    @Test func ignoresTheStatusOfAnExitedRunner() throws {
        try withLibrary { library in
            let attempt = try library.begin(VMCreation())
            let record = try library.publish(
                record(attempt, name: "Status Proof"), from: stage(attempt, in: library))
            let runtime = VMRuntime(library: library, record: record)
            let old = VMBoot(id: UUID(), networkConnected: false)
            let replacementLock = try VMFileLock(at: runtime.lock)
            defer { replacementLock.release() }
            try library.write(old, to: runtime.statusFile)
            #expect(runtime.status() == nil)
            #expect(throws: AgentVMError.self) { try runtime.request(.stop, boot: old) }
        }
    }

    @Test func expiresGuestContactWithoutAnotherRunnerWrite() throws {
        try withLibrary { library in
            let attempt = try library.begin(VMCreation())
            let record = try library.publish(
                record(attempt, name: "Guest Status Proof"), from: stage(attempt, in: library))
            let runtime = VMRuntime(library: library, record: record)
            let boot = VMBoot(id: UUID(), networkConnected: false, lastGuestContact: 100, guestSetupCompleted: true)
            try FileManager.default.createDirectory(at: runtime.session(boot.id), withIntermediateDirectories: false)
            let runner = try VMFileLock(at: runtime.lock)
            let session = try VMFileLock(at: runtime.session(boot.id).appending(path: "session.lock"))
            defer {
                session.release()
                runner.release()
            }
            try library.write(boot, to: runtime.statusFile)
            #expect(runtime.status(atUptime: 101)?.lastGuestContact == 100)
            let expired = try #require(runtime.status(atUptime: 106))
            #expect(expired.lastGuestContact == nil)
            #expect(expired.id == boot.id && expired.guestSetupCompleted == true)
        }
    }

    @Test func cancelsWithoutPublishingAPartialDisk() async throws {
        let library = try disposableLibrary()
        defer { removeFixture(library) }
        let image = library.root.appending(path: "placeholder.ipsw")
        try Data().write(to: image)
        var options = VMCreation()
        options.image = image
        let attempt = try library.begin(options)
        _ = try stage(attempt, in: library)
        let restore = VMRestore(library: library)
        restore.cancel()
        await #expect(throws: AgentVMError.self) { try await restore.run(attempt) }
        #expect(try library.records().isEmpty)
        #expect(try library.attempts().first?.status == .cancelled)
        #expect(
            !FileManager.default.fileExists(
                atPath: library.attemptDirectory(attempt.id).appending(path: "partial").path))
    }

    @Test func inheritedInstallerLockSurvivesCoordinatorExit() async throws {
        let library = try disposableLibrary()
        let child = Process()
        defer {
            if child.isRunning {
                child.terminate()
                Issue.record("The lease-test child was still running. Retained \(library.root.path).")
            } else {
                removeFixture(library)
            }
        }
        let attempt = try library.begin(VMCreation())
        let parent = try library.lockAttempt(attempt.id)
        let lease = try parent.childLease()
        child.executableURL = URL(filePath: "/bin/sleep")
        child.arguments = ["1"]
        child.standardInput = lease
        try child.run()
        try lease.close()
        parent.release()
        #expect(VMFileLock.isHeld(at: library.attemptLock(attempt.id)))
        #expect(throws: AgentVMError.self) { try library.discard(attempt.id) }
        try await waitForExit(child, seconds: 5)
        #expect(child.terminationStatus == 0)
        try library.discard(attempt.id)
        #expect(try library.attempts().isEmpty)
    }

    @Test(.enabled(if: RestoreTests.assistedAction == "prepare", "Run through the AgentVM Prepare Proof scheme."))
    func preparesVMForAssistedRestart() async throws {
        let progress = RestoreProofProgress()
        progress.show()
        defer { progress.close() }
        let store = try AssistedRestoreCheckpoint()
        defer { store.operationLock.release() }
        let library = store.library

        var reservation = try store.reservation()
        if let saved = reservation, let record = try store.preparedVM(matching: saved) {
            let identity = try store.machineIdentifier(of: record.id)
            try store.save(.init(vmID: record.id, machineIdentifier: identity))
            return
        }

        var options = VMCreation()
        guard let image = Self.proofImage else { throw AgentVMError("Select a readable proof restore image.") }
        options.image = image
        options.name = "AgentVM Live Restore Proof"
        let attempts = try library.attempts()
        guard attempts.count <= 1, try library.records().isEmpty,
            attempts.allSatisfy({ $0.options.name == options.name })
        else {
            throw AgentVMError("The proof library contains unexpected data at \(library.root.path).")
        }
        var attempt: VMCreationAttempt
        if let saved = attempts.first {
            attempt = saved
            attempt.options = options
        } else {
            guard reservation == nil else { throw AgentVMError("The reserved restore attempt is missing.") }
            attempt = try library.begin(options)
        }
        if reservation == nil {
            let saved = AssistedRestoreCheckpoint.Record(vmID: attempt.id, machineIdentifier: nil)
            try store.save(saved)
            reservation = saved
        }
        guard reservation?.vmID == attempt.id else {
            throw AgentVMError("The pending restore is different from the reserved proof VM.")
        }
        let record = try await restore(attempt, in: library, with: progress)
        let records = try library.records()
        try #require(records == [record])
        try #require(record.cpuCount == options.cpuCount)
        try #require(record.memoryGiB == options.memoryGiB)
        try #require(record.diskGiB == options.diskGiB)
        try store.save(.init(vmID: record.id, machineIdentifier: store.machineIdentifier(of: record.id)))
        print("Prepared a stopped VM for the assisted proof at \(library.root.path).")
    }

    @Test(.enabled(if: RestoreTests.assistedAction == "verify", "Run through the AgentVM Assisted Proof scheme."))
    func verifiesPreparedVMAtSetupAssistant() async throws {
        try await verifyPreparedVM(guestApp: false)
    }

    @Test(.enabled(if: RestoreTests.assistedAction == "guest", "Run through the AgentVM Guest Proof scheme."))
    func installsGuestAppAndReconnectsOffline() async throws {
        try await verifyPreparedVM(guestApp: true)
    }

    private func verifyPreparedVM(guestApp: Bool) async throws {
        let progress = RestoreProofProgress()
        progress.title = "Opening prepared VM…"
        progress.detail = "The proof uses the stopped VM saved by AgentVM Prepare Proof."
        progress.show()
        defer { progress.close() }
        let store = try AssistedRestoreCheckpoint()
        defer { store.operationLock.release() }
        guard let prepared = try store.reservation(), let identity = prepared.machineIdentifier,
            let restored = try store.preparedVM(matching: prepared)
        else {
            throw AgentVMError("Run preparesVMForAssistedRestart in the AgentVM Prepare Proof scheme first.")
        }
        let library = store.library
        let manager = guestApp ? proofManagerWindow(library: library) : nil
        defer {
            manager?.close()
            manager?.contentViewController = nil
        }
        var runner: Process?
        let runtime = VMRuntime(library: library, record: restored)
        if guestApp, FileManager.default.fileExists(atPath: runtime.guestSetupReceipt.path) {
            print("Resuming a guest app proof. This run verifies reconnection with the previously installed app.")
        }
        defer {
            if runner?.isRunning == true || VMFileLock.isHeld(at: runtime.lock) {
                Issue.record("The proof runner still owns data at \(library.root.path).")
            }
        }
        for bootNumber in 1...2 {
            progress.title = "Starting boot \(bootNumber) of 2…"
            progress.detail = "Wait for the guest console to open."
            progress.restoreFraction = nil
            progress.shutdownDeadline = nil
            let id = UUID()
            let child = try runtime.spawn(bootID: id, showConsole: true, offline: true)
            runner = child
            do {
                try await runProofVM(
                    runtime, process: child, id: id, number: bootNumber, progress: progress, guestApp: guestApp)
            } catch {
                progress.title = "Boot \(bootNumber) proof failed"
                progress.detail = error.localizedDescription
                progress.shutdownDeadline = nil
                let auxiliary = describeAuxiliaryStorage(at: runtime.directory.appending(path: "auxiliary"))
                throw AgentVMError(
                    "Restored VM boot \(bootNumber), pid \(child.processIdentifier): \(error.localizedDescription) "
                        + auxiliary)
            }
        }
        try #require(store.machineIdentifier(of: restored.id) == identity)
        try store.removeVerifiedLibrary(matching: prepared)
    }

    private func proofManagerWindow(library: VMLibrary) -> NSWindow {
        let content = ManagerView(library: library).frame(minWidth: 580, minHeight: 380)
        let window = NSWindow(contentViewController: NSHostingController(rootView: content))
        window.title = "AgentVM Proof Manager"
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 700, height: 450))
        if let screen = window.screen ?? NSScreen.main {
            let frame = screen.visibleFrame
            window.setFrameTopLeftPoint(NSPoint(x: frame.minX + 24, y: frame.maxY - 220))
        }
        window.orderBack(nil)
        return window
    }

    private func restore(
        _ attempt: VMCreationAttempt, in library: VMLibrary, with progress: RestoreProofProgress
    ) async throws -> VMRecord {
        let operation = VMRestore(library: library)
        let observe = Task {
            while !Task.isCancelled {
                if let fraction = operation.progress {
                    progress.title = "Restoring macOS…"
                    progress.restoreFraction = fraction
                }
                do {
                    try await Task.sleep(for: .milliseconds(250))
                } catch {
                    return
                }
            }
        }
        defer { observe.cancel() }
        return try await operation.run(attempt)
    }

    private func describeAuxiliaryStorage(at file: URL) -> String {
        var info = stat()
        guard lstat(file.path, &info) == 0 else { return "Auxiliary storage stat errno: \(errno)." }
        let descriptor = open(file.path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { return "Auxiliary storage open errno: \(errno)." }
        defer { close(descriptor) }
        let contention = flock(descriptor, LOCK_EX | LOCK_NB) == 0 ? 0 : errno
        return "Auxiliary inode \(info.st_ino), size \(info.st_size), flock errno \(contention) after runner exit."
    }

    private func runProofVM(
        _ runtime: VMRuntime, process: Process, id: UUID, number: Int, progress: RestoreProofProgress,
        guestApp: Bool
    ) async throws {
        do {
            let boot = try await runtime.waitForBoot(process, id: id)
            try #require(!boot.networkConnected)
            progress.title = "Boot \(number) of 2"
            if guestApp {
                try await waitForGuest(runtime, id: id, process: process, number: number, progress: progress)
                progress.detail =
                    "Check AgentVM-Guest and Network in AgentVM Proof Manager. "
                    + "Then choose Apple menu → Shut Down in the guest."
            } else {
                progress.detail =
                    "When macOS Setup Assistant appears, click inside the guest, press Command-Q, and choose Shut Down."
            }
            let deadline = ContinuousClock.now + .seconds(300)
            progress.shutdownDeadline = deadline
            try await waitForExit(process, until: deadline) {
                if let status = runtime.status(), status.id == id {
                    try #require(!status.networkConnected, "Keep guest networking disconnected throughout the proof.")
                }
            }
            guard process.terminationReason == .exit, process.terminationStatus == 0 else {
                let log = try String(contentsOf: runtime.logFile, encoding: .utf8)
                throw AgentVMError("The proof runner exited unsuccessfully. \(log)")
            }
        } catch {
            // Setup Assistant may need confirmation. Stop only the child this fixture created.
            if process.isRunning { process.terminate() }
            try await waitForExit(process, seconds: 5)
            throw error
        }
        guard !VMFileLock.isHeld(at: runtime.lock), runtime.status() == nil else {
            throw AgentVMError("The disposable VM runner still owns the disk at \(runtime.directory.path).")
        }
        try #require(runtime.hasCleanShutdown(), "The VM runner did not record a clean guest shutdown.")
        progress.title = "Clean shutdown detected"
        progress.detail = number == 1 ? "Starting the same VM again." : "Both boots shut down cleanly."
        progress.shutdownDeadline = nil
    }

    private func waitForGuest(
        _ runtime: VMRuntime, id: UUID, process: Process, number: Int, progress: RestoreProofProgress
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(300)
        progress.shutdownDeadline = deadline
        progress.detail =
            number == 1
            ? "Finish macOS Setup Assistant. In Finder, open My Shared Files → AgentVM Setup → AgentVM-Guest. "
                + "Select Open at login, then choose Install & Connect."
            : "Sign in to the same guest account. Wait for AgentVM-Guest to connect with the VM network disconnected."
        while process.isRunning, ContinuousClock.now < deadline {
            if let status = runtime.status(), status.id == id {
                try #require(!status.networkConnected, "This proof requires the guest IP network to stay disconnected.")
                if status.guestIsConnected() {
                    try #require(status.guestSetupCompleted == true)
                    return
                }
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw AgentVMError("AgentVM-Guest did not connect on boot \(number).")
    }

    private func waitForExit(_ process: Process, seconds: Int) async throws {
        try await waitForExit(process, until: .now + .seconds(seconds))
    }

    private func waitForExit(
        _ process: Process, until deadline: ContinuousClock.Instant, check: () throws -> Void = {}
    ) async throws {
        while process.isRunning, ContinuousClock.now < deadline {
            try check()
            try await Task.sleep(for: .milliseconds(150))
        }
        guard !process.isRunning else { throw AgentVMError("The disposable process did not exit.") }
    }

    nonisolated private static var assistedAction: String? {
        ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"]
    }

    nonisolated private static var proofImage: URL? {
        let file = URL(filePath: #filePath)
        let reference = (0..<5).reduce(file) { parent, _ in parent.deletingLastPathComponent() }
        let cached = reference.appending(path: "agentvm/.agentvm/installers/UniversalMac_27.3_26C62_Restore.ipsw")
        let image = ProcessInfo.processInfo.environment["AGENTVM_PROOF_IPSW"].map { URL(filePath: $0) } ?? cached
        return FileManager.default.isReadableFile(atPath: image.path) ? image : nil
    }

    private func stage(_ attempt: VMCreationAttempt, in library: VMLibrary) throws -> URL {
        let url = library.attemptDirectory(attempt.id).appending(path: "partial")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func record(_ attempt: VMCreationAttempt, name: String) -> VMRecord {
        VMRecord(id: attempt.id, name: name, release: "27.3", build: "proof", diskGiB: 160, cpuCount: 4, memoryGiB: 8)
    }

    private func withLibrary(_ body: (VMLibrary) throws -> Void) throws {
        let library = try disposableLibrary()
        defer { removeFixture(library) }
        try body(library)
    }

    private func disposableLibrary() throws -> VMLibrary {
        let directory = URL(filePath: "/tmp").resolvingSymlinksInPath().appending(path: "avm-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        try Data(directory.lastPathComponent.utf8).write(to: directory.appending(path: ".proof-owner"))
        return VMLibrary(root: directory)
    }

    private func removeFixture(_ library: VMLibrary) {
        do {
            let root = library.root
            let marker = try String(contentsOf: root.appending(path: ".proof-owner"), encoding: .utf8)
            guard marker == root.lastPathComponent else { throw AgentVMError("Disposable library ownership changed.") }
            try FileManager.default.removeItem(at: root)
        } catch {
            Issue.record("Could not clean up the disposable proof library: \(error)")
        }
    }
}
