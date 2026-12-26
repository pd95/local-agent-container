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
        run.trackShutdown(restarted, until: deadline)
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

    @Test func aNewToolJobRequiresXcodeFirstLaunchAndAnotherRestart() throws {
        let jobID = UUID()
        let first = GuestSetupPlan.RestartEvidence(guestBoot: UUID(), consoleUser: 501)
        let second = GuestSetupPlan.RestartEvidence(guestBoot: UUID(), consoleUser: 501)
        var previous = makeRun()
        previous.receive(first)
        previous.receive(second)
        var progress = previous.progress
        progress.beginTools(jobID, selected: [.xcode])
        #expect(progress.generation != previous.progress.generation)

        var run = VMRefreshRun(progress: progress, bootID: jobID, activeToolJobID: jobID)
        run.receive(second)
        #expect(run.snapshot(shutdown: nil).refresh?.tools == .working)
        #expect(run.progress.restart.baseline == nil)
        let xcode = GuestDeveloperToolsReport.Result(
            tool: .xcode, version: "27.3", build: "27C47", needsFirstLaunch: true)
        run.progress.recordTools(.init(jobID: jobID, phase: .complete, results: [xcode]))
        run.receive(second)
        #expect(run.snapshot(shutdown: nil).refresh?.xcode?.build == "27C47")
        #expect(run.progress.restart.baseline == nil)
        let acknowledgement = GuestRefreshPlan.Action(
            id: UUID(), planID: run.progress.generation, bootID: jobID, kind: .xcodeReady, guest: second)
        run.receive(second, action: acknowledgement)
        #expect(run.progress.restart.baseline == second)
        #expect(run.progress.verifiedGuest == nil)
        let persisted = try JSONEncoder().encode(run.progress)
        let reopened = try JSONDecoder().decode(VMRefreshProgress.self, from: persisted)
        #expect(reopened == run.progress)
    }

    @Test func unrelatedToolJobsKeepOutstandingRequirements() {
        var progress = makeRun().progress
        let failed = UUID()
        progress.beginTools(failed, selected: [.commandLineTools])
        progress.recordTools(.init(jobID: failed, phase: .failed))
        let xcode = UUID()
        progress.beginTools(xcode, selected: [.xcode])
        progress.recordTools(
            .init(
                jobID: xcode, phase: .complete,
                results: [.init(tool: .xcode, version: "27.3", build: "27C47", needsFirstLaunch: true)]))
        let codex = UUID()
        progress.beginTools(codex, selected: [.codex])
        progress.recordTools(.init(jobID: codex, phase: .complete, results: [.init(tool: .codex, version: "0.179.0")]))
        #expect(progress.unresolvedTools == [.commandLineTools])
        #expect(progress.pendingXcode?.build == "27C47")
        var run = VMRefreshRun(progress: progress, bootID: codex, activeToolJobID: codex)
        run.receive(.init(guestBoot: UUID(), consoleUser: 501))
        #expect(run.progress.restart.baseline == nil)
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
        .init(progress: .init(vmID: UUID(), predecessor: UUID()), bootID: UUID(), activeToolJobID: nil)
    }

    private func finalizeAction(
        for run: VMRefreshRun, guest: GuestSetupPlan.RestartEvidence
    ) -> GuestRefreshPlan.Action {
        .init(id: UUID(), planID: run.progress.generation, bootID: run.bootID, kind: .finalize, guest: guest)
    }
}
