import Foundation
import Testing

@testable import AgentVM

struct VMRefreshRunTests {
    @Test func onlyAReconnectedAccountCanFinalizeAndTheRequestCannotBeReplayed() {
        let original = GuestSetupPlan.RestartEvidence(guestBoot: UUID(), consoleUser: 501)
        let restarted = GuestSetupPlan.RestartEvidence(guestBoot: UUID(), consoleUser: 501)
        let otherAccount = GuestSetupPlan.RestartEvidence(guestBoot: restarted.guestBoot, consoleUser: 502)
        var run = makeRun()
        let action = finalizeAction(for: run, guest: restarted)

        run.receive(original)
        let beforeRestart = run.receive(original, action: action)
        #expect(!beforeRestart)
        run.receive(otherAccount)
        let wrongUser = run.receive(otherAccount, action: action)
        #expect(!wrongUser)
        run.receive(restarted)
        let stale = GuestRefreshPlan.Action(
            id: UUID(), planID: UUID(), bootID: run.bootID, kind: .finalize, guest: restarted)
        let wrongGeneration = run.receive(restarted, action: stale)
        #expect(!wrongGeneration)
        let accepted = run.receive(restarted, action: action)
        #expect(accepted)
        #expect(!run.canFinalizeCleanStop())
        let deadline = ContinuousClock.now + .seconds(20)
        run.trackShutdown(until: deadline)
        #expect(run.canFinalizeCleanStop())
        #expect(!run.canFinalizeCleanStop(at: deadline))
        let duplicate = run.receive(restarted, action: action)
        #expect(!duplicate)
        let newKernel = GuestSetupPlan.RestartEvidence(guestBoot: UUID(), consoleUser: 501)
        let retry = finalizeAction(for: run, guest: newKernel)
        let unobserved = run.receive(newKernel, action: retry)
        #expect(!unobserved)
        run.receive(newKernel)
        let staleKernel = run.receive(restarted, action: finalizeAction(for: run, guest: restarted))
        #expect(!staleKernel)
        #expect(run.progress.verifiedGuest == newKernel)
        let acceptedRetry = run.receive(newKernel, action: retry)
        #expect(acceptedRetry)
        #expect(!run.canFinalizeCleanStop())
    }

    @Test func legacyFinalizeIsAcknowledgedWithoutAuthorizingDesktopShutdown() throws {
        let original = GuestSetupPlan.RestartEvidence(guestBoot: UUID(), consoleUser: 501)
        let restarted = GuestSetupPlan.RestartEvidence(guestBoot: UUID(), consoleUser: 501)
        var run = makeRun()
        run.receive(original)
        run.receive(restarted)
        var originalAction = finalizeAction(for: run, guest: restarted)
        originalAction.session = nil
        let encoded = try JSONEncoder().encode(originalAction)
        let action = try JSONDecoder().decode(GuestRefreshPlan.Action.self, from: encoded)
        let accepted = run.receive(restarted, action: action)
        #expect(accepted && run.finalizing && run.finalizingSession == nil)
        let snapshot = run.snapshot(shutdown: .waiting)
        #expect(snapshot.refresh?.handledFinalizeID == action.id && snapshot.refresh?.shutdown == .requested)
        run.trackShutdown(until: .now + .seconds(90))
        #expect(run.canFinalizeCleanStop())
        run.cancelFinalization()
        #expect(!run.canFinalizeCleanStop())
        let replay = run.receive(restarted, action: action)
        #expect(!replay)
        let retry = run.receive(restarted, action: finalizeAction(for: run, guest: restarted))
        #expect(retry && run.finalizingSession != nil)
    }

    @Test func canceledFinalizationCannotAuthorizeAnotherCleanStop() throws {
        let original = GuestSetupPlan.RestartEvidence(guestBoot: UUID(), consoleUser: 501)
        let restarted = GuestSetupPlan.RestartEvidence(guestBoot: UUID(), consoleUser: 501)
        var run = makeRun()
        run.receive(original)
        run.receive(restarted)
        let action = finalizeAction(for: run, guest: restarted)
        let accepted = run.receive(restarted, action: action)
        #expect(accepted)
        let initiating = try #require(action.session)
        let replacement = GuestShutdown.Session(guestBoot: restarted.guestBoot, user: 501, app: UUID())
        #expect(run.finalizingSession == initiating)
        #expect(!run.matchesFinalizingSession(replacement))
        #expect(run.matchesFinalizingSession(initiating))
        #expect(!run.canFinalizeCleanStop())
        run.trackShutdown(until: .now + .seconds(90))
        #expect(run.canFinalizeCleanStop())
        run.cancelFinalization()
        #expect(!run.canFinalizeCleanStop())
        #expect(run.snapshot(shutdown: .forceAvailable).refresh?.shutdown == .tryAgain)
        let replay = run.receive(restarted, action: action)
        #expect(!replay)
        let retry = run.receive(restarted, action: finalizeAction(for: run, guest: restarted))
        #expect(retry)
        #expect(!run.canFinalizeCleanStop())
    }

    @Test func refreshQueueChangesInvalidatePriorRestartAndFinalization() throws {
        let original = GuestSetupPlan.RestartEvidence(guestBoot: UUID(), consoleUser: 501)
        let restarted = GuestSetupPlan.RestartEvidence(guestBoot: UUID(), consoleUser: 501)
        var run = makeRun()
        run.receive(original)
        run.receive(restarted)
        var queue = GuestInstallationQueue(vm: run.progress.vmID)
        #expect(run.progress.matchesQueue(queue))
        let stale = finalizeAction(for: run, guest: restarted)
        try queue.edit(.installOnline(.codex), revision: queue.revision)
        #expect(!run.progress.matchesQueue(queue))
        run.progress.observeQueue(queue)
        #expect(run.snapshot(shutdown: nil).refresh?.tools == .needsAttention)
        #expect(run.progress.verifiedGuest == nil)
        let premature = run.receive(restarted, action: stale)
        #expect(!premature)
        let session = GuestShutdown.Session(guestBoot: restarted.guestBoot, user: 501, app: UUID())
        let claimed = queue.claim(boot: run.bootID, session: session)
        let job = try #require(claimed)
        let attempt = try #require(job.attempt)
        try queue.finishOnline(
            job: job.id, attempt: attempt, session: session, result: .init(tool: .codex, version: "1.2.3"))
        run.progress.observeQueue(queue)
        #expect(run.progress.matchesQueue(queue))
        run.receive(restarted)
        #expect(run.progress.verifiedGuest == nil)
        let next = GuestSetupPlan.RestartEvidence(guestBoot: UUID(), consoleUser: 501)
        run.receive(next)
        let finalize = finalizeAction(for: run, guest: next)
        let accepted = run.receive(next, action: finalize)
        #expect(accepted)
        try queue.edit(.clearCompleted, revision: queue.revision)
        #expect(!run.progress.matchesQueue(queue))
    }

    @Test func unfinishedLegacyRefreshCannotPublish() throws {
        var run = makeRun()
        let queue = GuestInstallationQueue(vm: run.progress.vmID)
        run.progress.unresolvedTools = [.commandLineTools]
        let encoded = try JSONEncoder().encode(run.progress)
        let reopened = try JSONDecoder().decode(VMRefreshProgress.self, from: encoded)
        #expect(!reopened.matchesQueue(queue))
        run.progress.unresolvedTools = []
        run.progress.pendingXcode = .init(version: "27.3", build: "27C47")
        #expect(!run.progress.matchesQueue(queue))
    }

    @Test func manualCleanShutdownAndGuidedReadinessUseTheExistingReceipt() throws {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = VMLibrary(root: folder)
        try library.prepare()
        let record = VMRecord(
            id: UUID(), name: "Refresh", release: "27.3", build: "proof", diskGiB: 64, cpuCount: 4, memoryGiB: 8,
            refreshSourceRevisionID: UUID())
        let runtime = VMRuntime(library: library, record: record)
        try FileManager.default.createDirectory(at: runtime.directory, withIntermediateDirectories: false)
        for file in ["identity", "disk.asif", "hardware", "auxiliary"] {
            try Data([1]).write(to: runtime.directory.appending(path: file))
        }
        let bootID = UUID()
        var progress = try #require(try runtime.readRefreshProgress())
        try runtime.recordCleanShutdown(bootID: bootID)
        #expect(runtime.hasCleanShutdown())
        #expect(!runtime.refreshIsReadyToSave())
        progress.finalizedBootID = bootID
        try runtime.writeRefreshProgress(progress)
        #expect(runtime.refreshIsReadyToSave())
        try runtime.clearCleanShutdown()
        #expect(!runtime.refreshIsReadyToSave())
        try runtime.recordCleanShutdown(bootID: UUID())
        #expect(runtime.hasCleanShutdown())
        #expect(!runtime.refreshIsReadyToSave())
    }

    private func makeRun() -> VMRefreshRun {
        .init(progress: .init(vmID: UUID(), predecessor: UUID()), bootID: UUID())
    }

    private func finalizeAction(
        for run: VMRefreshRun, guest: GuestSetupPlan.RestartEvidence
    ) -> GuestRefreshPlan.Action {
        let session = GuestShutdown.Session(guestBoot: guest.guestBoot, user: guest.consoleUser, app: UUID())
        return .init(
            id: UUID(), planID: run.progress.generation, bootID: run.bootID, kind: .finalize, guest: guest,
            session: session)
    }
}
