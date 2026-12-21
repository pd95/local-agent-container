import AppKit
import Foundation
import SwiftUI
import Testing

@testable import AgentVM

@Suite(.serialized)
@MainActor
struct VMTemporaryCloneProofTests {
    private struct ConsoleCue: Codable {
        let vm: String
        let pid: Int32
        let bootID: UUID
        let instruction: String
    }

    private nonisolated static let enabled = ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "keychain"
    private let account = VMGuestAccount(
        fullName: "Temporary Clone Proof", username: "temporaryproof", installGuestAutomatically: true)
    private let keptName = "AgentVM Proof — Temporary Clone to Keep"
    private let discardedName = "AgentVM Proof — Temporary Clone to Discard"
    private let baseName = "Temporary Clone Proof Base"
    private let cue = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: ".build/temporary-clone-proof-state.json")

    @Test(.enabled(if: VMTemporaryCloneProofTests.enabled))
    func preparesTemporaryCloneBase() async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let (work, leases) = try await seed.workingCopy(for: .temporaryClone, guestAccount: account)
        defer { for lease in leases.reversed() { lease.release() } }
        let checkpoint = try #require(try work.reservation())
        let source = try #require(try work.preparedVM(matching: checkpoint))
        let runtime = VMRuntime(library: work.library, record: source)
        let store = VMBaseStore(library: work.library)
        try #require(try store.revisions().isEmpty)
        let progress = RestoreProofProgress()
        progress.title = "Preparing the temporary clone proof base…"
        progress.show()
        defer { progress.close() }
        _ = try await VMGuestSetupCoordinator(runtime: runtime).runAutomaticSetup(
            password: UUID().uuidString + "aA7!", until: .retired
        ) { progress.title = $0.rawValue }
        let journal = try #require(try runtime.readGuestSetupJournal())
        try #require(journal.provesRetirement && runtime.hasCleanShutdown(bootID: journal.request.bootID))
        var ordinary = source
        ordinary.guestAccount = nil
        do {
            let stopped = try runtime.lockStoppedRecord(busy: "The temporary clone proof seed is running.")
            defer { for lease in stopped.reversed() { lease.release() } }
            try work.library.write(ordinary, to: runtime.directory.appending(path: "vm.json"))
        }
        _ = try store.save(source: ordinary, name: baseName)
    }

    @Test(.enabled(if: VMTemporaryCloneProofTests.enabled))
    func opensTemporaryCloneForNativeRestart() async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let work = try seed.openOwnedWorkspace(.temporaryClone)
        let library = work.library
        let clone = try await createInManager(in: library)
        let runtime = VMRuntime(library: library, record: clone)
        let (boot, process) = try await start(runtime)
        try publish(
            boot, pid: process.processIdentifier, for: runtime,
            instruction: "Restart from the guest Apple menu and wait for Finder.")
    }

    @Test(.enabled(if: VMTemporaryCloneProofTests.enabled))
    func keepsTemporaryCloneAfterRestartAndForceStop() async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let library = try seed.openOwnedWorkspace(.temporaryClone).library
        let clone = try record(named: keptName, in: library)
        let runtime = VMRuntime(library: library, record: clone)
        let expected = try library.read(ConsoleCue.self, from: cue)
        let boot = try #require(runtime.status())
        try #require(expected.vm == clone.name && expected.bootID == boot.id)
        try #require(boot.guestIsConnected() && clone.temporaryClone == true)
        try runtime.request(.stop, boot: boot)
        let deadline = ContinuousClock.now + .seconds(25)
        while ContinuousClock.now < deadline {
            if let state = runtime.status(), state.id == boot.id, state.shutdown == .forceAvailable {
                try runtime.request(.forceStop, boot: state)
                try await waitForStopped(runtime)
                try #require(try record(named: keptName, in: library) == clone)
                try #require(!runtime.hasCleanShutdown(bootID: boot.id))
                return
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw AgentVMError("The temporary proof clone did not reach Force Stop.")
    }

    @Test(.enabled(if: VMTemporaryCloneProofTests.enabled))
    func makesARunningTemporaryClonePermanentAndKeepsItAfterShutdown() async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let library = try seed.openOwnedWorkspace(.temporaryClone).library
        let clone = try record(named: keptName, in: library)
        try #require(clone.temporaryClone == true)
        let runtime = VMRuntime(library: library, record: clone)
        let (boot, process) = try await start(runtime)
        let model = ManagerModel(library: library)
        model.makePermanent(clone)
        var expected = clone
        expected.temporaryClone = nil
        try #require(try record(named: keptName, in: library) == expected)
        try #require(runtime.status()?.id == boot.id)
        try await shutDown(runtime, boot: boot, process: process)
        try #require(runtime.hasCleanShutdown(bootID: boot.id))
        try #require(try record(named: keptName, in: library) == expected)
    }

    @Test(.enabled(if: VMTemporaryCloneProofTests.enabled))
    func retiresOnlyTheTemporaryCloneAndItsSavedPasswordAfterCleanShutdown() async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let work = try seed.openOwnedWorkspace(.temporaryClone)
        let checkpoint = try #require(try work.reservation())
        let library = work.library
        let clone = try await create(discardedName, in: library)
        let kept = try record(named: keptName, in: library)
        let original = try #require(try library.records().first { $0.id == checkpoint.vmID })
        let base = try proofBase(in: library)
        let runtime = VMRuntime(library: library, record: clone)
        let identity = try #require(try VMBaseTest.Directory.identity(at: runtime.directory))
        let files = FileManager.default
        let trash = try files.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: library.root, create: true)
        let trashed = trash.appending(path: runtime.directory.lastPathComponent)
        try #require(try VMBaseTest.Directory.identity(at: trashed) == nil)
        defer {
            if (try? VMBaseTest.Directory.identity(at: trashed)) == identity { try? files.removeItem(at: trashed) }
        }
        let subject = VMAdministratorKeychain.Subject(vm: clone)
        let store = try VMAdministratorKeychain(target: subject.target(in: library))
        try store.save(.init(username: account.username, password: "disposable-proof-only"))
        defer { try? store.forget() }

        let (boot, process) = try await start(runtime)
        try await shutDown(runtime, boot: boot, process: process)
        try #require(try VMBaseTest.Directory.identity(at: trashed) == identity)
        try #require(try store.savedUsername() == nil)
        try #require(try VMBaseStore(library: library).currentRevisions() == [base])
        try files.removeItem(at: trashed)
        try work.removeCloneWorkspace(
            matching: checkpoint, records: [original, kept], revisions: [base], workspace: .temporaryClone)
        try FileManager.default.removeItem(at: cue)
    }

    private func proofBase(in library: VMLibrary) throws -> VMBaseRevision {
        let bases = try VMBaseStore(library: library).currentRevisions()
        try #require(bases.count == 1)
        return try #require(bases.first { $0.name == baseName })
    }

    private func createInManager(in library: VMLibrary) async throws -> VMRecord {
        let base = try proofBase(in: library)
        let model = ManagerModel(library: library)
        model.reload()
        model.selection = base.id
        let content = NSHostingController(rootView: ManagerView(model: model))
        let window = NSWindow(contentViewController: content)
        window.title = "AgentVM Temporary Clone Proof"
        window.setContentSize(NSSize(width: 850, height: 610))
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        defer { window.close() }
        let deadline = ContinuousClock.now + .seconds(80)
        while ContinuousClock.now < deadline {
            if let clone = try library.records().first(where: { $0.name == keptName }) {
                try #require(clone.baseRevisionID == base.id && clone.temporaryClone == true)
                return clone
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw AgentVMError("The temporary clone was not created through the proof Manager.")
    }

    private func create(_ name: String, in library: VMLibrary) async throws -> VMRecord {
        let base = try proofBase(in: library)
        var options = VMCloneOptions(base: base)
        options.name = name
        options.temporary = true
        let model = ManagerModel(library: library)
        try await model.createClone(from: base, options: options)
        let record = try record(named: name, in: library)
        try #require(record.id == model.selection && record.temporaryClone == true && record.temporaryTest != true)
        return record
    }

    private func record(named name: String, in library: VMLibrary) throws -> VMRecord {
        try #require(try library.records().first { $0.name == name && $0.baseRevisionID != nil })
    }

    private func start(_ runtime: VMRuntime) async throws -> (VMBoot, Process) {
        let bootID = UUID()
        let process = try runtime.spawn(bootID: bootID, showConsole: true, offline: true)
        _ = try await runtime.waitForBoot(process, id: bootID)
        let deadline = ContinuousClock.now + .seconds(40)
        while process.isRunning, ContinuousClock.now < deadline {
            if let boot = runtime.status(), boot.id == bootID, boot.guestIsConnected() {
                try #require(!boot.networkConnected)
                return (boot, process)
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw AgentVMError("AgentVM-Guest did not connect in the temporary proof VM.")
    }

    private func shutDown(_ runtime: VMRuntime, boot: VMBoot, process: Process) async throws {
        try publish(
            boot, pid: process.processIdentifier, for: runtime,
            instruction: "Confirm normal macOS shutdown in the disposable clone.")
        try runtime.request(.stop, boot: boot)
        let deadline = ContinuousClock.now + .seconds(60)
        while process.isRunning, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(250)) }
        try #require(!process.isRunning, "The temporary proof runner did not exit.")
        try #require(process.terminationReason == .exit && process.terminationStatus == 0)
    }

    private func publish(_ boot: VMBoot, pid: Int32, for runtime: VMRuntime, instruction: String) throws {
        let state = ConsoleCue(vm: runtime.record.name, pid: pid, bootID: boot.id, instruction: instruction)
        try runtime.library.write(state, to: cue)
    }

    private func waitForStopped(_ runtime: VMRuntime) async throws {
        let deadline = ContinuousClock.now + .seconds(60)
        while VMFileLock.isHeld(at: runtime.lock), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(250))
        }
        try #require(!VMFileLock.isHeld(at: runtime.lock), "The temporary proof runner did not shut down.")
    }
}
