import AppKit
import Darwin
import Foundation
import SwiftUI
import Testing

@testable import AgentVM

@Suite(.serialized)
@MainActor
struct VMTestRunRecoveryProofTests {
    private struct Proof: Codable {
        let library: URL
        let libraryDirectory: VMBaseTest.Directory
        let seedLibrary: URL
        let seedLibraryDirectory: VMBaseTest.Directory
        let seedID: UUID
        let seedFiles: [VMFileIdentity]
        var donor: VMRecord
        let donorDirectory: VMBaseTest.Directory
        let baseName: String
        var preparationBoot: UUID?
        var base: VMBaseRevision?
        var baseFiles: [VMFileIdentity]?
    }

    private struct Cue: Codable {
        let managerPID: Int32
        let managerTitle: String
        let selected: String
        var phase: String
        var testVM: String?
        var vmID: UUID?
        var bootID: UUID?
        var testDirectory: VMBaseTest.Directory?
        var directoryWitnessedAtFailure: Bool?
    }

    private nonisolated static let enabled = ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "test-run"
    private let output = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: ".build", directoryHint: .isDirectory)
    private var checkpoint: URL { output.appending(path: "test-run-recovery-checkpoint.json") }
    private var cue: URL { output.appending(path: "test-run-recovery-state.json") }
    private var observation: URL { output.appending(path: "test-run-recovery-resume.json") }

    @Test(.enabled(if: VMTestRunRecoveryProofTests.enabled))
    func preparesTheSavedSeedCopyInTheRegularLibrary() async throws {
        let operation = try proofOperation()
        defer { operation.release() }
        try #require(!FileManager.default.fileExists(atPath: checkpoint.path), "A recovery proof already owns a donor.")
        let seedStore = try AssistedRestoreCheckpoint()
        defer { seedStore.operationLock.release() }
        let reserved = try #require(try seedStore.reservation(), "The saved AgentVM Prepare Proof seed is required.")
        let seed = try #require(try seedStore.preparedVM(matching: reserved))
        let source = VMRuntime(library: seedStore.library, record: seed)
        let seedIdentity = try #require(try VMBaseTest.Directory.identity(at: seedStore.library.root))
        let seedLeases = try source.lockStoppedRecord(busy: "The saved AgentVM seed is running.")
        defer { for lock in seedLeases.reversed() { lock.release() } }
        try #require(try seedStore.preparedVM(matching: reserved, alreadyLocked: true) == seed)
        let library = VMLibrary.configured(environment: [:])
        let identity = try #require(try VMBaseTest.Directory.identity(at: library.root))
        try #require(identity != seedIdentity && seed.isCloneSource && seed.baseRevisionID == nil)
        let original = try files(in: source.directory)
        let tag = UUID().uuidString.prefix(8)
        let account = VMGuestAccount(
            fullName: "Test Run Recovery Proof", username: "testrunproof", installGuestAutomatically: true)
        let donor = try await copySeed(
            from: source, into: library, name: "AgentVM Proof — Test Run Donor \(tag)",
            account: account)
        let directory = try #require(try VMBaseTest.Directory.identity(at: library.instance(donor.id)))
        var proof = Proof(
            library: library.root, libraryDirectory: identity, seedLibrary: seedStore.library.root,
            seedLibraryDirectory: seedIdentity, seedID: seed.id, seedFiles: original,
            donor: donor, donorDirectory: directory, baseName: "AgentVM Proof — Test Run Recovery \(tag)")
        try library.write(proof, to: checkpoint)
        let runtime = VMRuntime(library: library, record: donor)
        _ = try await VMGuestSetupCoordinator(runtime: runtime).runAutomaticSetup(
            password: UUID().uuidString + "aA7!", until: .retired
        ) { print($0.rawValue) }
        let journal = try #require(try runtime.readGuestSetupJournal())
        try #require(journal.provesRetirement && runtime.hasCleanShutdown(bootID: journal.request.bootID))
        let stopped = try runtime.lockStoppedRecord(busy: "The recovery proof donor is still starting.")
        defer { for lock in stopped.reversed() { lock.release() } }
        proof.donor.guestAccount = nil
        proof.preparationBoot = journal.request.bootID
        try library.write(proof.donor, to: runtime.directory.appending(path: "vm.json"))
        try library.write(proof, to: checkpoint)
        try verifySeed(proof, alreadyLocked: true)
    }

    @Test(.enabled(if: VMTestRunRecoveryProofTests.enabled))
    func opensOnlyTheRecoveryDonorForLoginPreparation() async throws {
        let operation = try proofOperation()
        defer { operation.release() }
        let (library, proof) = try openProof()
        let runtime = try donor(proof, in: library)
        try #require(proof.base == nil && runtime.status()?.networkConnected != true)
        let title = "AgentVM Test Run Donor Proof"
        let window = showManager(in: library, selection: proof.donor.id, title: title)
        defer { close(window) }
        let initial = Cue(managerPID: getpid(), managerTitle: title, selected: proof.donor.name, phase: "donor")
        try library.write(initial, to: cue)
        defer { try? FileManager.default.removeItem(at: cue) }
        let deadline = ContinuousClock.now + .seconds(240)
        while window.isVisible, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(200)) }
        try #require(!window.isVisible, "Close the donor proof Manager after a normal guest shutdown.")
        try verifyDonorShutdown(runtime, proof: proof)
    }

    @Test(.enabled(if: VMTestRunRecoveryProofTests.enabled))
    func savesThePreparedRecoveryBaseAndRemovesOnlyItsDonor() throws {
        let operation = try proofOperation()
        defer { operation.release() }
        let (library, saved) = try openProof()
        var proof = saved
        let store = VMBaseStore(library: library)
        if proof.base == nil {
            let runtime = try donor(proof, in: library)
            try verifyDonorShutdown(runtime, proof: proof)
            let base = try store.save(source: runtime.record, name: proof.baseName)
            proof.base = base
            proof.baseFiles = try files(in: store.directory(base.id))
            try library.write(proof, to: checkpoint)
        }
        _ = try verifyBase(proof, in: library)
        let expected = library.instance(proof.donor.id)
        if try VMBaseTest.Directory.identity(at: expected) != nil {
            let runtime = try donor(proof, in: library)
            let ownership = proof.donorDirectory
            let trash = VMLibraryTrash(library: library) { location in
                guard location == expected, try VMBaseTest.Directory.identity(at: location) == ownership else {
                    throw AgentVMError("The owned Test Run proof donor changed before cleanup.")
                }
                try FileManager.default.removeItem(at: location)
                return nil
            }
            try trash.move(trash.candidate(for: .vm(runtime.record)))
        }
        try #require(try VMBaseTest.Directory.identity(at: expected) == nil)
        try verifySeed(proof)
    }

    @Test(.enabled(if: VMTestRunRecoveryProofTests.enabled))
    func recordsGuestRecoveryOnTheEarlierObservedBoot() throws {
        let operation = try proofOperation()
        defer { operation.release() }
        let (library, proof) = try openProof()
        let base = try verifyBase(proof, in: library)
        let store = VMBaseTestStore(library: library)
        var witnessed = try readProofFile(Cue.self, from: observation)
        let test = try #require(try store.journal(base.id))
        let directory = try #require(test.directory)
        try #require(witnessed.selected == base.name && witnessed.phase == "needsGuest")
        try #require(test.phase == .needsGuest && !store.isBusy(base.id))
        try #require(witnessed.vmID == test.vmID && witnessed.bootID == test.bootID)
        if let previous = witnessed.testDirectory { try #require(previous == directory) }
        let runtime = try #require(try store.runtime(for: test))
        let boot = try #require(runtime.status())
        try store.validate(boot, for: test)
        try #require(boot.guestIsConnected(), "Open AgentVM-Guest in the original test VM first.")
        witnessed.directoryWitnessedAtFailure = witnessed.testDirectory != nil
        witnessed.testDirectory = directory
        witnessed.phase = "guestConnected"
        try library.write(witnessed, to: observation)
    }

    @Test(.enabled(if: VMTestRunRecoveryProofTests.enabled))
    func verifiesCheckAgainReusesTheOriginalBootAndCleansUp() async throws {
        let operation = try proofOperation()
        defer { operation.release() }
        let (library, proof) = try openProof()
        let base = try verifyBase(proof, in: library)
        let store = VMBaseTestStore(library: library)
        let title = "AgentVM Test Run Recovery Proof"
        var state = Cue(managerPID: getpid(), managerTitle: title, selected: base.name, phase: "start")
        var missing: VMBaseTest?
        if let test = try store.journal(base.id) {
            let witnessed = try readProofFile(Cue.self, from: observation)
            try #require(witnessed.selected == base.name && witnessed.vmID == test.vmID)
            let directory = try #require(
                witnessed.testDirectory, "The first observer did not record the test directory.")
            try #require(witnessed.bootID == test.bootID && test.directory == directory)
            if test.phase == .needsGuest {
                let runtime = try #require(try store.runtime(for: test))
                let boot = try #require(
                    runtime.status(), "The originally witnessed test boot is no longer running.")
                try store.validate(boot, for: test)
                try #require(["needsGuest", "guestConnected"].contains(witnessed.phase))
                state.phase = "needsGuest"
            } else {
                try #require(
                    witnessed.phase == "guestConnected" && [.stopping, .retiring, .passed].contains(test.phase))
                state.phase = "guestConnected"
            }
            missing = test
            state.vmID = test.vmID
            state.bootID = test.bootID
            state.testVM = witnessed.testVM
            state.testDirectory = directory
            state.directoryWitnessedAtFailure = witnessed.directoryWitnessedAtFailure
        }
        let window = showManager(in: library, selection: base.id, title: title)
        defer { close(window) }
        try library.write(state, to: cue)
        defer { try? FileManager.default.removeItem(at: cue) }

        let deadline = ContinuousClock.now + .seconds(275)
        while window.isVisible, ContinuousClock.now < deadline {
            if let test = try store.journal(base.id) {
                if let missing {
                    try #require(test.vmID == missing.vmID && test.bootID == missing.bootID)
                    try #require(test.directory == missing.directory)
                }
                if test.phase == .needsGuest, !store.isBusy(base.id),
                    let runtime = try store.runtime(for: test), let boot = runtime.status()
                {
                    try store.validate(boot, for: test)
                    if missing == nil {
                        try #require(!boot.guestIsConnected() && test.directory != nil)
                        try #require(test.message?.contains("open AgentVM-Guest") == true)
                        missing = test
                        state.phase = "needsGuest"
                        state.testVM = runtime.record.name
                        state.vmID = test.vmID
                        state.bootID = boot.id
                        state.testDirectory = test.directory
                        state.directoryWitnessedAtFailure = true
                        try library.write(state, to: observation)
                        try library.write(state, to: cue)
                    } else if state.phase == "needsGuest", boot.guestIsConnected() {
                        state.phase = "guestConnected"
                        try library.write(state, to: observation)
                        try library.write(state, to: cue)
                    }
                } else if test.phase == .passed, state.phase != "passed" {
                    try #require(state.phase == "guestConnected" && missing != nil)
                    try #require(test.passedBeforeRetirement == true && test.completedAt != nil)
                    try verifyRemoved(test, store: store)
                    try #require(try verifyBase(proof, in: library) == base)
                    state.phase = "passed"
                    try library.write(state, to: cue)
                    let result = output.appending(path: "test-run-recovery-result.json")
                    try library.write(state, to: result)
                }
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        try #require(state.phase == "passed" && !window.isVisible, "Proof stopped in phase \(state.phase).")
        try verifySeed(proof)
        try FileManager.default.removeItem(at: observation)
        try FileManager.default.removeItem(at: checkpoint)
    }

    private func proofOperation() throws -> VMFileLock {
        try VMFileLock(at: output.appending(path: "test-run-recovery-proof.lock"))
    }

    private func openProof() throws -> (VMLibrary, Proof) {
        let library = VMLibrary.configured(environment: [:])
        let proof = try readProofFile(Proof.self, from: checkpoint)
        try #require(library.root == proof.library)
        try #require(try VMBaseTest.Directory.identity(at: library.root) == proof.libraryDirectory)
        return (library, proof)
    }

    private func readProofFile<Value: Decodable>(_ type: Value.Type, from url: URL) throws -> Value {
        let (file, size) = try GuestDeveloperToolsJob.openFile(url)
        defer { try? file.close() }
        var info = stat()
        let limit = 65_536
        guard fstat(file.fileDescriptor, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0,
            (1...Int64(limit)).contains(size), let data = try file.read(upToCount: limit + 1), data.count == size
        else { throw AgentVMError("Could not verify the Test Run recovery checkpoint.") }
        return try JSONDecoder().decode(type, from: data)
    }

    private func donor(_ proof: Proof, in library: VMLibrary) throws -> VMRuntime {
        let runtime = VMRuntime(library: library, record: proof.donor)
        try #require(proof.donor.id != proof.seedID && proof.donor.name.hasPrefix("AgentVM Proof — Test Run Donor "))
        try #require(try VMBaseTest.Directory.identity(at: runtime.directory) == proof.donorDirectory)
        try #require(try library.records().contains(proof.donor))
        return runtime
    }

    private func copySeed(
        from source: VMRuntime, into library: VMLibrary, name: String, account: VMGuestAccount
    ) async throws -> VMRecord {
        let seed = source.record
        let draft = VMRecord(
            id: UUID(), name: name, release: seed.release, build: seed.build, diskGiB: seed.diskGiB,
            cpuCount: seed.cpuCount, memoryGiB: seed.memoryGiB, minimumResources: seed.minimumResources,
            networkOnStart: false, guestAccount: account)
        let stage = library.root.appending(path: ".cloning-\(draft.id.uuidString)")
        try FileManager.default.createDirectory(
            at: stage, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let identity = try #require(try VMBaseTest.Directory.identity(at: stage))
        defer {
            if (try? VMBaseTest.Directory.identity(at: stage)) == identity {
                try? FileManager.default.removeItem(at: stage)
            }
        }
        let original = source.directory
        try await Task.detached {
            for name in ["disk.asif", "hardware", "auxiliary", "identity", "mac-address"] {
                try VMBaseStore.copyFile(
                    at: original.appending(path: name), to: stage.appending(path: name), mode: 0o600)
            }
        }.value
        try Task.checkCancellation()
        try #require(try VMBaseTest.Directory.identity(at: stage) == identity)
        return try library.publish(draft, from: stage)
    }

    private func verifyDonorShutdown(_ runtime: VMRuntime, proof: Proof) throws {
        let prepared = try #require(proof.preparationBoot)
        let receipt = try runtime.library.read(
            VMCleanShutdown.self, from: runtime.directory.appending(path: "clean-shutdown.json"))
        try #require(
            runtime.status() == nil && receipt.bootID != prepared && runtime.hasCleanShutdown(bootID: receipt.bootID))
    }

    private func verifySeed(_ proof: Proof, alreadyLocked: Bool = false) throws {
        let library = VMLibrary(root: proof.seedLibrary, mustExist: true)
        try #require(try VMBaseTest.Directory.identity(at: library.root) == proof.seedLibraryDirectory)
        let seed = try #require(try library.records().first { $0.id == proof.seedID })
        let runtime = VMRuntime(library: library, record: seed)
        try #require(alreadyLocked || !VMFileLock.isHeld(at: runtime.lock))
        try #require(try files(in: runtime.directory) == proof.seedFiles)
    }

    private func verifyBase(_ proof: Proof, in library: VMLibrary) throws -> VMBaseRevision {
        let base = try #require(proof.base)
        let store = VMBaseStore(library: library)
        try #require(base.name == proof.baseName && base.sourceVMID == proof.donor.id)
        try #require(try store.currentRevisions().contains(base))
        try #require(try files(in: store.directory(base.id)) == proof.baseFiles)
        return base
    }

    private func verifyRemoved(_ test: VMBaseTest, store: VMBaseTestStore) throws {
        let library = store.library
        let id = test.vmID.uuidString
        let stage = library.root.appending(path: ".cloning-\(id)")
        let retired = library.root.appending(path: "base-tests/.retired-\(id)")
        try #require(try store.runtime(for: test) == nil)
        try #require(try [stage, retired].allSatisfy { try VMBaseTest.Directory.identity(at: $0) == nil })
    }

    private func files(in directory: URL) throws -> [VMFileIdentity] {
        try ["disk.asif", "hardware", "auxiliary"].map { try VMFileIdentity(of: directory.appending(path: $0)) }
    }

    private func showManager(in library: VMLibrary, selection: UUID, title: String) -> NSWindow {
        let model = ManagerModel(library: library)
        model.reload()
        model.selection = selection
        let window = NSWindow(contentViewController: NSHostingController(rootView: ManagerView(model: model)))
        window.title = title
        window.setContentSize(NSSize(width: 860, height: 650))
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        return window
    }

    private func close(_ window: NSWindow) {
        window.close()
        window.contentViewController = nil
    }
}
