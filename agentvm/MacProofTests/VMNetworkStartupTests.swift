import Foundation
import Testing

@testable import AgentVM

@MainActor
struct VMNetworkStartupTests {
    @Test func savesTheStartupChoiceOnlyForTheCurrentStoppedRecord() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "avm-network-\(UUID().uuidString)")
        let library = VMLibrary(root: folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        try library.prepare()
        let stage = folder.appending(path: "fixture")
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
        let record = try library.publish(
            VMRecord(
                id: UUID(), name: "Network fixture", release: "27.3", build: "fixture", diskGiB: 1, cpuCount: 2,
                memoryGiB: 4),
            from: stage)
        let runtime = VMRuntime(library: library, record: record)
        #expect(record.connectsNetworkOnStart)
        let runner = try VMFileLock(at: runtime.lock)
        #expect(throws: AgentVMError.self) { try runtime.setNetworkOnStart(false) }
        runner.release()
        try runtime.setNetworkOnStart(false)
        let saved = try currentRecord(in: library)
        #expect(!saved.connectsNetworkOnStart)
        #expect(throws: AgentVMError.self) { try runtime.setNetworkOnStart(true) }
        await #expect(throws: AgentVMError.self) { try await runtime.start(showConsole: false) }
        try VMRuntime(library: library, record: saved).setNetworkOnStart(true)
        #expect(try currentRecord(in: library).networkOnStart == true)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "ssh-network"))
    func bootsTheSavedNetworkChoiceFromADisposableRestoreCopy() async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let (store, leases) = try await seed.workingCopy(for: .startupNetwork)
        defer { for lease in leases.reversed() { lease.release() } }
        let reservation = try store.reservation()
        let checkpoint = try #require(reservation)
        do {
            for connected in [false, true] {
                let current = try currentRecord(in: store.library)
                try VMRuntime(library: store.library, record: current).setNetworkOnStart(connected)
                let saved = try currentRecord(in: store.library)
                try await checkStartup(VMRuntime(library: store.library, record: saved), connected: connected)
            }
        } catch {
            try store.removeVerifiedLibrary(matching: checkpoint)
            throw error
        }
        try store.removeVerifiedLibrary(matching: checkpoint)
    }

    @Test(.enabled(if: MacOSRestoreProof.isEnabled("ssh-network")))
    func bootsRefreshVMsWithTheirChosenStartupNetwork() async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let checkpoint = try #require(try seed.reservation())
        let source = try #require(try seed.preparedVM(matching: checkpoint))
        let root = FileManager.default.temporaryDirectory.appending(path: "avm-refresh-network-\(UUID())")
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let library = VMLibrary(root: root, mustExist: true)
        defer { removeStoppedFixture(library) }
        try library.prepare()
        try copyBaseSource(source, from: seed, to: library, matching: checkpoint)

        let bases = VMBaseStore(library: library)
        for connected in [false, true] {
            let base = try bases.save(source: source, name: connected ? "Connected Base" : "Disconnected Base")
            let draft = try await VMCloneStore(library: library).createRefresh(from: base, networkOnStart: connected)
            let saved = try #require(try library.records().first { $0.id == draft.id })
            try #require(saved.refreshSourceRevisionID == base.id && saved.networkOnStart == connected)
            try await checkStartup(VMRuntime(library: library, record: saved), connected: connected, showConsole: false)
        }
    }

    private func copyBaseSource(
        _ source: VMRecord, from seed: AssistedRestoreCheckpoint, to library: VMLibrary,
        matching checkpoint: AssistedRestoreCheckpoint.Record
    ) throws {
        let runtime = VMRuntime(library: seed.library, record: source)
        let launch = try VMFileLock(at: runtime.directory.appending(path: "launch.lock"))
        defer { launch.release() }
        let running = try VMFileLock(at: runtime.lock)
        defer { running.release() }
        try #require(try seed.preparedVM(matching: checkpoint, alreadyLocked: true) == source)
        let stage = library.root.appending(path: "base-source", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
        for file in ["disk.asif", "hardware", "auxiliary", "identity", "mac-address"] {
            try VMBaseStore.copyFile(
                at: runtime.directory.appending(path: file), to: stage.appending(path: file), mode: 0o600)
        }
        let copied = try library.publish(source, from: stage)
        // The installer left the seed stopped. This test supplies the receipt for the synthetic source VM.
        try VMRuntime(library: library, record: copied).recordCleanShutdown(bootID: UUID())
    }

    private func removeStoppedFixture(_ library: VMLibrary) {
        do {
            try library.requireOwnedDirectory(library.root)
            let records = try library.records()
            var leases: [VMFileLock] = []
            defer { for lease in leases.reversed() { lease.release() } }
            for record in records {
                let runtime = VMRuntime(library: library, record: record)
                leases.append(try VMFileLock(at: runtime.directory.appending(path: "launch.lock")))
                leases.append(try VMFileLock(at: runtime.lock))
            }
            try FileManager.default.removeItem(at: library.root)
        } catch {
            Issue.record("Could not clean up disposable refresh proof at \(library.root.path): \(error)")
        }
    }

    private func currentRecord(in library: VMLibrary) throws -> VMRecord {
        let records = try library.records()
        return try #require(records.first)
    }

    private func checkStartup(_ runtime: VMRuntime, connected: Bool, showConsole: Bool = true) async throws {
        let bootID = UUID()
        let runner = try runtime.spawn(bootID: bootID, showConsole: showConsole)
        do {
            let boot = try await runtime.waitForBoot(runner, id: bootID)
            try #require(boot.networkConnected == connected)
            if showConsole {
                // Keep the console available for targeted accessibility inspection.
                try await Task.sleep(for: .seconds(12))
            }
        } catch {
            try await VMGuestSetupCoordinator.stopOwnedRunner(runner)
            throw error
        }
        try await VMGuestSetupCoordinator.stopOwnedRunner(runner)
    }
}
