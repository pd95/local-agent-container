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

    private func currentRecord(in library: VMLibrary) throws -> VMRecord {
        let records = try library.records()
        return try #require(records.first)
    }

    private func checkStartup(_ runtime: VMRuntime, connected: Bool) async throws {
        let bootID = UUID()
        let runner = try runtime.spawn(bootID: bootID, showConsole: true)
        do {
            let boot = try await runtime.waitForBoot(runner, id: bootID)
            try #require(boot.networkConnected == connected)
            // Keep the console available for targeted accessibility inspection.
            try await Task.sleep(for: .seconds(12))
        } catch {
            try await VMGuestSetupCoordinator.stopOwnedRunner(runner)
            throw error
        }
        try await VMGuestSetupCoordinator.stopOwnedRunner(runner)
    }
}
