import Darwin
import Foundation
import Testing

@testable import AgentVM

@MainActor
struct VMUnattendedSmokeTests {
    private let cloneName = "Unattended Smoke Copy"
    private let cue = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: ".build/unattended-smoke-library.json")
    private var refreshCue: URL { cue.deletingLastPathComponent().appending(path: "unattended-refresh-library.json") }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "automatic-guest"))
    func verifiesManagerCloneAndRefreshAndLiveTestRunDetails() async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        for file in [cue, refreshCue] {
            guard unlink(file.path) == 0 || errno == ENOENT else {
                throw AgentVMError("Could not clear an unattended proof cue.")
            }
        }
        defer { for file in [cue, refreshCue] { _ = unlink(file.path) } }
        let progress = RestoreProofProgress()
        progress.title = "Preparing the unattended proof…"
        progress.detail = "Using a disposable copy of the saved guest."
        progress.show()
        defer { progress.close() }

        let account = VMGuestAccount(
            fullName: "Unattended AgentVM Proof", username: "smokeproof", installGuestAutomatically: true)
        let (work, leases) = try await seed.workingCopy(for: .unattendedSmoke, guestAccount: account)
        defer { for lease in leases.reversed() { lease.release() } }
        let checkpoint = try #require(try work.reservation())
        let original = try #require(try work.preparedVM(matching: checkpoint))
        let library = work.library
        let runtime = VMRuntime(library: library, record: original)
        var records = [original]
        var revision: VMBaseRevision?
        do {
            _ = try await VMGuestSetupCoordinator(runtime: runtime).runAutomaticSetup(
                password: UUID().uuidString + "aA7!", until: .retired
            ) { progress.title = $0.rawValue }
            let source = try useRetiredCopyAsFixture(runtime, work: work, checkpoint: checkpoint)
            records = [source]
            progress.title = "Waiting for Clone and Start in Manager…"
            progress.detail = "Use the disposable library and create “\(cloneName)”."
            try library.write(library.root.path, to: cue)
            let clone = try await waitForClone(in: library)
            records.append(clone)
            let clonedRuntime = VMRuntime(library: library, record: clone)
            let boot = try await waitForGuest(in: clonedRuntime)
            try #require(!boot.networkConnected && clone.networkOnStart == false)
            progress.title = "Manager clone booted offline"
            try await stopManagerVM(clonedRuntime, boot: boot)

            progress.title = "Checking Guest Details in a temporary Test Run…"
            let base = try VMBaseStore(library: library).save(source: source, name: "Guest Details Proof Base")
            revision = base
            try await verifyReport(from: base, in: library)

            let draft = try await VMCloneStore(library: library).createRefresh(from: base, networkOnStart: false)
            records.append(draft)
            let refreshRuntime = VMRuntime(library: library, record: draft)
            progress.title = "Waiting for Start Refresh VM in Manager…"
            progress.detail = "Use the saved base's action to resume its stopped draft."
            try library.write(library.root.path, to: refreshCue)
            let resumed = try await waitForGuest(in: refreshRuntime, timeout: .seconds(90))
            try #require(!resumed.networkConnected && draft.refreshSourceRevisionID == base.id)
            try #require(try library.records().count == records.count)
            try await stopManagerVM(refreshRuntime, boot: resumed, after: .seconds(12))
        } catch {
            try work.removeUnattendedSmoke(matching: checkpoint, records: records, revision: revision)
            throw error
        }
        try work.removeUnattendedSmoke(matching: checkpoint, records: records, revision: revision)
    }

    private func useRetiredCopyAsFixture(
        _ runtime: VMRuntime, work: AssistedRestoreCheckpoint, checkpoint: AssistedRestoreCheckpoint.Record
    ) throws -> VMRecord {
        let leases = try runtime.lockStoppedRecord(busy: "The disposable source still owns its runner lock.")
        defer { for lease in leases.reversed() { lease.release() } }
        let saved = try #require(try runtime.readGuestSetupJournal())
        try #require(saved.phase == .retired && saved.provesRetirement)
        try #require(runtime.hasCleanShutdown(bootID: saved.request.bootID))
        try #require(try work.preparedVM(matching: checkpoint, alreadyLocked: true) == runtime.record)
        var fixture = runtime.record
        fixture.guestAccount = nil
        fixture.networkOnStart = false
        try runtime.library.write(fixture, to: runtime.directory.appending(path: "vm.json"))
        return fixture
    }

    private func waitForClone(in library: VMLibrary) async throws -> VMRecord {
        let deadline = ContinuousClock.now + .seconds(75)
        while ContinuousClock.now < deadline {
            if let clone = try library.records().first(where: { $0.name == cloneName }) { return clone }
            try await Task.sleep(for: .milliseconds(150))
        }
        throw AgentVMError("Manager did not publish the disposable clone.")
    }

    private func waitForGuest(in runtime: VMRuntime, timeout: Duration = .seconds(50)) async throws -> VMBoot {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let boot = runtime.status(), boot.guestIsConnected() { return boot }
            try await Task.sleep(for: .milliseconds(150))
        }
        throw AgentVMError("AgentVM-Guest did not connect in \(runtime.record.name).")
    }

    private func stopManagerVM(_ runtime: VMRuntime, boot: VMBoot, after delay: Duration = .seconds(6)) async throws {
        try await Task.sleep(for: delay)
        guard let current = runtime.status(), current.id == boot.id else { return }
        try runtime.request(.stop, boot: current)
        let deadline = ContinuousClock.now + .seconds(28)
        while VMFileLock.isHeld(at: runtime.lock), ContinuousClock.now < deadline {
            if let stopping = runtime.status(), stopping.id == boot.id, stopping.shutdown == .forceAvailable {
                try runtime.request(.forceStop, boot: stopping)
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        try #require(!VMFileLock.isHeld(at: runtime.lock), "The owned Manager VM could not be stopped for cleanup.")
    }

    private func verifyReport(from base: VMBaseRevision, in library: VMLibrary) async throws {
        let store = VMBaseTestStore(library: library)
        let lease = try store.lockOperation(base.id)
        defer { lease.release() }
        var test = VMBaseTest(baseID: base.id, vmID: UUID(), bootID: UUID(), phase: .starting)
        let record = try await VMCloneStore(library: library).createVM(
            from: base, options: VMCloneOptions(base: base), testRunID: test.vmID)
        let runtime = VMRuntime(library: library, record: record)
        test.directory = try VMBaseTest.Directory.identity(at: runtime.directory)
        let journal = library.root.appending(path: "base-tests/\(base.id.uuidString).json")
        try library.write(test, to: journal)
        let runner = try runtime.spawn(bootID: test.bootID, showConsole: false, offline: true)
        do {
            let boot = try await runtime.waitForBoot(runner, id: test.bootID)
            try store.validate(boot, for: test)
            lease.release()
            let operation = Task { try await store.checkAgain(base.id) }
            do {
                let report = try await waitForReport(in: store, test: test)
                #expect(!report.macOSVersion.isEmpty)
                #expect(report.macOSBuild != nil)
                #expect(report.availableBytes.map { $0 > 0 } == true)
                print("Offline Test Run reported macOS \(report.macOSSummary) with \(report.freeStorageSummary) free.")
            } catch {
                operation.cancel()
                _ = await operation.result
                throw error
            }
            operation.cancel()
            _ = await operation.result
        } catch {
            lease.release()
            try await VMGuestSetupCoordinator.stopOwnedRunner(runner)
            try await store.discard(base.id, expectedRunID: test.vmID)
            throw error
        }
        try await VMGuestSetupCoordinator.stopOwnedRunner(runner)
        try await store.discard(base.id, expectedRunID: test.vmID)
    }

    private func waitForReport(in store: VMBaseTestStore, test: VMBaseTest) async throws -> GuestDetails {
        let deadline = ContinuousClock.now + .seconds(45)
        while ContinuousClock.now < deadline {
            guard let current = try store.journal(test.baseID), current.bootID == test.bootID else { break }
            if current.phase == .stopping || current.phase == .passed {
                return try #require(current.guestDetails, "The offline guest did not report details.")
            }
            try await Task.sleep(for: .milliseconds(150))
        }
        throw AgentVMError("The disposable Test Run did not reach the guest-details checkpoint.")
    }
}
