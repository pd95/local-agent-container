import Foundation
import Testing

@testable import AgentVM

@Suite(.serialized)
@MainActor
struct VMRefreshUpdateProofTests {
    private struct ConsoleCue: Codable {
        let vm: String
        let vmID: UUID
        let pid: Int32
        let bootID: UUID
    }

    private nonisolated static let enabled = ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "keychain"
    private let cue = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: ".build/refresh-update-proof-state.json")
    private let baseName = "Software Update Proof Base"

    @Test(.enabled(if: VMRefreshUpdateProofTests.enabled))
    func opensOfflineRefreshForSoftwareUpdate() async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let account = VMGuestAccount(
            fullName: "Software Update Proof", username: "refreshupdateproof", installGuestAutomatically: true)
        let (work, leases) = try await seed.workingCopy(for: .refreshUpdate, guestAccount: account)
        defer { for lease in leases.reversed() { lease.release() } }
        let checkpoint = try #require(try work.reservation())
        var source = try #require(try work.preparedVM(matching: checkpoint))
        let library = work.library
        let runtime = VMRuntime(library: library, record: source)
        let progress = RestoreProofProgress()
        progress.title = "Preparing the Software Update proof…"
        progress.detail = "Using a disposable copy of the saved guest."
        progress.show()
        defer { progress.close() }
        _ = try await VMGuestSetupCoordinator(runtime: runtime).runAutomaticSetup(
            password: UUID().uuidString + "aA7!", until: .retired
        ) { progress.title = $0.rawValue }
        let journal = try #require(try runtime.readGuestSetupJournal())
        try #require(journal.provesRetirement && runtime.hasCleanShutdown(bootID: journal.request.bootID))
        do {
            let stopped = try runtime.lockStoppedRecord(busy: "The Software Update proof seed is running.")
            defer { for lease in stopped.reversed() { lease.release() } }
            source.guestAccount = nil
            try library.write(source, to: runtime.directory.appending(path: "vm.json"))
        }
        let base = try VMBaseStore(library: library).save(source: source, name: baseName)
        let draft = try await VMCloneStore(library: library).createRefresh(from: base, networkOnStart: false)
        try #require(draft.refreshSourceRevisionID == base.id && draft.baseRevisionID == nil)
        let refresh = VMRuntime(library: library, record: draft)
        let bootID = UUID()
        let child = try refresh.spawn(bootID: bootID, showConsole: true, offline: true)
        _ = try await refresh.waitForBoot(child, id: bootID)
        let deadline = ContinuousClock.now + .seconds(45)
        while child.isRunning, ContinuousClock.now < deadline {
            if let boot = refresh.status(), boot.id == bootID, boot.guestIsConnected() {
                try #require(!boot.networkConnected)
                let console = ConsoleCue(vm: draft.name, vmID: draft.id, pid: child.processIdentifier, bootID: bootID)
                try library.write(console, to: cue)
                return
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw AgentVMError("AgentVM-Guest did not connect in the offline refresh proof VM.")
    }

    @Test(.enabled(if: VMRefreshUpdateProofTests.enabled))
    func removesSoftwareUpdateProofAfterNativeShutdown() throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let work = try seed.openOwnedWorkspace(.refreshUpdate)
        let library = work.library
        let expected = try library.read(ConsoleCue.self, from: cue)
        let checkpoint = try #require(try work.reservation())
        let base = try #require(try VMBaseStore(library: library).currentRevisions().first { $0.name == baseName })
        let records = try library.records()
        let source = try #require(records.first { $0.id == checkpoint.vmID })
        let draft = try #require(records.first { $0.id == expected.vmID && $0.name == expected.vm })
        try work.removeRefreshUpdateWorkspace(
            matching: checkpoint, source: source, draft: draft, base: base, bootID: expected.bootID)
        try FileManager.default.removeItem(at: cue)
    }
}
