import Foundation
import Testing

@testable import AgentVM

@MainActor
struct VMForceStopProofTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "automatic-guest"))
    func stopsAnUnresponsiveShutdownAndRestartsOffline() async throws {
        let progress = RestoreProofProgress()
        progress.title = "Preparing the Force Stop proof…"
        progress.detail = "Using a disposable copy of the saved macOS VM."
        progress.show()
        defer { progress.close() }

        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let account = VMGuestAccount(
            fullName: "Force Stop Proof", username: "stopproof", installGuestAutomatically: true)
        let (work, leases) = try await seed.workingCopy(for: .forceStop, guestAccount: account)
        defer { for lease in leases.reversed() { lease.release() } }
        let checkpoint = try #require(try work.reservation())
        let record = try #require(try work.preparedVM(matching: checkpoint))
        try VMRuntime(library: work.library, record: record).rename("Force Stop Proof VM")
        let namedRecord = try #require(try work.preparedVM(matching: checkpoint))
        let runtime = VMRuntime(library: work.library, record: namedRecord)
        var runners: [Process] = []

        do {
            let setup = try await VMGuestSetupCoordinator(runtime: runtime).runAutomaticSetup(
                password: UUID().uuidString + "aA7!"
            ) { progress.title = $0.rawValue }
            let original = try #require(setup)
            runners.append(original)
            try await verifyForceStop(runtime, runner: original, progress: progress)

            progress.title = "Restarting the same VM offline…"
            let nextID = UUID()
            let restarted = try runtime.spawn(bootID: nextID, showConsole: true, offline: true)
            runners.append(restarted)
            let nextBoot = try await runtime.waitForBoot(restarted, id: nextID)
            #expect(!nextBoot.networkConnected && nextBoot.shutdown == nil)
            let deadline = ContinuousClock.now + .seconds(35)
            while runtime.status()?.guestIsConnected() != true, restarted.isRunning, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(200))
            }
            try #require(runtime.status()?.guestIsConnected() == true, "The restarted guest did not reconnect.")
        } catch {
            try await stopOwned(runners)
            try work.removeVerifiedLibrary(matching: checkpoint)
            throw error
        }
        try await stopOwned(runners)
        try work.removeVerifiedLibrary(matching: checkpoint)
    }

    private func verifyForceStop(_ runtime: VMRuntime, runner: Process, progress: RestoreProofProgress) async throws {
        progress.title = "Requesting a normal shutdown…"
        progress.detail = "Leave the disposable guest’s shutdown confirmation open for this check."
        let boot = try #require(runtime.status())
        #expect(!boot.networkConnected && boot.shutdown == nil)
        try runtime.request(.console, boot: boot)
        let requestedAt = ContinuousClock.now
        try runtime.request(.stop, boot: boot)
        let waiting = try await waitForShutdown(.waiting, of: runtime, bootID: boot.id, timeout: .seconds(3))
        try runtime.request(.forceStop, boot: waiting)
        try await Task.sleep(for: .seconds(4))
        #expect(runner.isRunning)
        #expect(runtime.status()?.shutdown == .waiting)
        try runtime.request(.stop, boot: waiting)

        let eligible = try await waitForShutdown(.forceAvailable, of: runtime, bootID: boot.id, timeout: .seconds(13))
        #expect(requestedAt.duration(to: .now) >= .seconds(15))
        progress.title = "Force Stop is available…"
        progress.detail = "Checking the console before forcing off this disposable VM."
        try await Task.sleep(for: .seconds(10))
        try runtime.request(.forceStop, boot: eligible)
        let deadline = ContinuousClock.now + .seconds(12)
        while runner.isRunning, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(150)) }
        try #require(runner.isRunning == false, "The disposable VM did not force-stop.")
        #expect(runner.terminationStatus == EXIT_SUCCESS)
        #expect(runtime.status() == nil)
        #expect(!VMFileLock.isHeld(at: runtime.lock))
        #expect(!FileManager.default.fileExists(atPath: runtime.session(eligible.id).path))
        #expect(!runtime.hasCleanShutdown())
    }

    private func waitForShutdown(
        _ state: VMBoot.Shutdown, of runtime: VMRuntime, bootID: UUID, timeout: Duration
    ) async throws -> VMBoot {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            guard let boot = runtime.status(), boot.id == bootID else {
                throw AgentVMError("The disposable VM stopped before the force-stop check finished.")
            }
            if boot.shutdown == state { return boot }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw AgentVMError("The disposable VM did not report the expected shutdown state.")
    }

    private func stopOwned(_ runners: [Process]) async throws {
        for runner in runners.reversed() { try await VMGuestSetupCoordinator.stopOwnedRunner(runner) }
    }
}
