import Foundation
import Testing

@testable import AgentVM

struct VMSetupProgressTests {
    @Test func publishesPlanAndProgressWithTheVM() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let library = VMLibrary(root: root)
        try library.prepare()
        defer { try? FileManager.default.removeItem(at: root) }
        let stage = root.appending(path: "fixture")
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
        let id = UUID()
        let plan = try VMSetupPlan(id: id, installers: nil)
        let record = VMRecord(
            id: id, name: "Setup proof", release: "27.3", build: "26C62", diskGiB: 80, cpuCount: 4, memoryGiB: 8,
            setupPlan: plan)
        _ = try library.publish(record, from: stage)
        let reopened = try #require(library.records().first)
        #expect(reopened.setupPlan == plan)
        let state = try VMRuntime(library: library, record: reopened).setupSnapshot(boot: nil)
        #expect(state[.restore]?.status == .complete)
        #expect(state[.administrator]?.status == .pending)
        #expect(state[.guest]?.status == .pending)
        #expect(try VMRuntime(library: library, record: reopened).setupHistory()?[.restore]?.latest.status == .complete)
    }

    @Test func publishesInitialQueueWithRequiredJobsAndIndependentSetupSteps() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = VMLibrary(root: root)
        try library.prepare()
        let stage = root.appending(path: "fixture")
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
        let vm = UUID()
        var draft = GuestInstallationQueue(vm: UUID())
        try draft.edit(.installOnline(.commandLineTools), revision: draft.revision)
        let first = try #require(draft.waiting.first)
        try draft.edit(.installOnline(.homebrew, after: first.id), revision: draft.revision)
        let queue = try draft.initialQueue(for: vm)
        let ids = Set(queue.jobs.map(\.id))
        #expect(queue.vm == vm && queue.jobs.last?.prerequisite == queue.jobs.first?.id)
        #expect(!ids.contains(first.id))
        var plan = try VMSetupPlan(id: vm, installers: nil)
        plan.softwareJobs = ids
        let record = VMRecord(
            id: vm, name: "Initial queue", release: "27.3", build: "26C62", diskGiB: 80, cpuCount: 4, memoryGiB: 8,
            setupPlan: plan)
        try library.write(queue, to: stage.appending(path: VMInstallationQueueStore.filename))
        let published = try library.publish(record, from: stage)
        let runtime = VMRuntime(library: library, record: published)
        #expect(try runtime.installationQueue.read() == queue)
        #expect(try runtime.setupSnapshot(boot: nil)[.software]?.status == .waitingForGuest)
        #expect(!runtime.canStartGuestCommands())
        #expect(throws: GuestDeveloperToolsError.self) {
            try runtime.installationQueue.update { try $0.edit(.cancel(queue.jobs[0].id), revision: $0.revision) }
        }
        let session = GuestShutdown.Session(guestBoot: UUID(), user: 501, app: UUID())
        let boot = VMBoot(id: UUID(), networkConnected: true)
        try runtime.recordSetupGuestContact(nil, restartEvidence: nil, boot: boot)
        for tool in [GuestDeveloperTool.commandLineTools, .homebrew] {
            try runtime.installationQueue.update { state in
                let claimed = state.claim(boot: boot.id, session: session)
                let job = try #require(claimed)
                let attempt = try #require(job.attempt)
                try state.finishOnline(
                    job: job.id, attempt: attempt, session: session, result: .init(tool: tool, version: "1.2.3"))
            }
        }
        try runtime.recordSetupGuestContact(nil, restartEvidence: nil, boot: boot)
        let snapshot = try runtime.setupSnapshot(boot: boot)
        #expect(snapshot[.software]?.status == .complete && snapshot[.guest]?.status == .complete)
        #expect(!snapshot.isComplete)
    }

    @Test func keepsTheLastFailureThroughRetryWithoutCopyingInstallerOutput() throws {
        let (plan, selection) = try fixture()
        var progress = VMSetupProgress(plan: plan, supportsGuest: true)
        let boot = UUID()
        progress.claim(selection, bootID: boot)
        let claimed = progress
        let marker = "synthetic output marker"
        progress.record(.init(jobID: UUID(), phase: .failed, results: [.init(tool: .xcode, failure: marker)]))
        let failedAt = Date(timeIntervalSince1970: 100)
        progress.recordHistory(since: claimed, at: failedAt, reason: .installationFailed)
        #expect(progress.history == nil)
        progress.record(.init(jobID: boot, phase: .failed, results: [.init(tool: .xcode, failure: marker)]))
        progress.recordHistory(since: claimed, at: failedAt, reason: .installationFailed)
        let failure = try #require(progress.history?[.xcode]?.latest)
        #expect(failure.status == .paused && failure.date == failedAt)
        let serialized = try JSONEncoder().encode(progress.history)
        #expect(!String(decoding: serialized, as: UTF8.self).contains(marker))

        let failed = progress
        progress.retryPaused()
        progress.recordHistory(since: failed, at: failedAt + 1, reason: .retryRequested)
        let retryBoot = UUID()
        progress.claim(selection, bootID: retryBoot)
        let retry = progress
        progress.record(.init(jobID: retryBoot, phase: .complete, results: [.init(tool: .xcode, version: "27.3")]))
        progress.recordHistory(since: retry, at: failedAt + 2)
        progress.recordHistory(since: retry, at: failedAt + 3)
        let reopened = try JSONDecoder().decode(VMSetupProgress.self, from: JSONEncoder().encode(progress))
        #expect(reopened.history?[.xcode]?.latest.status == .complete)
        #expect(reopened.history?[.xcode]?.latest.date == failedAt + 2)
        #expect(reopened.history?[.xcode]?.previousFailure == failure)
    }

    @Test func readsLegacyProgressAndIgnoresMalformedOptionalHistory() throws {
        let (plan, _) = try fixture()
        let progress = VMSetupProgress(plan: plan, supportsGuest: true)
        let bytes = try JSONEncoder().encode(progress)
        let legacy = try JSONDecoder().decode(VMSetupProgress.self, from: bytes)
        #expect(legacy.history == nil && legacy.steps == progress.steps)
        var json = try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        json["history"] = "corrupted history"
        let corrupt = try JSONSerialization.data(withJSONObject: json)
        let recovered = try JSONDecoder().decode(VMSetupProgress.self, from: corrupt)
        #expect(recovered.history?.isEmpty == true && recovered.steps == progress.steps)
    }

    @Test(arguments: [true, false])
    func reconcilesOnlyTheMatchingTerminalReportWhenSetupBootEnds(matching: Bool) throws {
        let (plan, selection) = try fixture()
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let library = VMLibrary(root: root)
        defer { try? FileManager.default.removeItem(at: root) }
        try library.prepare()
        let stage = root.appending(path: "fixture")
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
        let record = try library.publish(
            VMRecord(
                id: UUID(), name: "Setup end proof", release: "27.3", build: "26C62", diskGiB: 80, cpuCount: 4,
                memoryGiB: 8, setupPlan: plan), from: stage)
        let runtime = VMRuntime(library: library, record: record)
        let boot = UUID()
        var progress = VMSetupProgress(plan: plan, supportsGuest: true)
        progress.claim(selection, bootID: boot)
        try library.write(progress, to: runtime.directory.appending(path: VMSetupProgress.filename))
        let report = GuestDeveloperToolsReport(
            jobID: matching ? boot : UUID(), phase: .complete, results: [.init(tool: .xcode, version: "27.3")])
        let run = VMDeveloperToolsRun(runtime: runtime, id: report.jobID)
        try run.write(report)
        try FileManager.default.setAttributes([.posixPermissions: 0o622], ofItemAtPath: run.statusFile.path)
        #expect(VMDeveloperToolsRun.readPersistedStatus(in: runtime) == nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: run.statusFile.path)

        try runtime.recordSetupBootEnded(UUID())
        #expect(try runtime.setupHistory() == nil)
        try runtime.recordSetupBootEnded(boot)
        let saved = try runtime.setupHistory()?[.xcode]?.latest
        #expect(saved?.status == (matching ? .complete : .paused))
        #expect(saved?.reason == (matching ? nil : .installationInterrupted))
        try runtime.recordSetupBootEnded(boot)
        #expect(try runtime.setupHistory()?[.xcode]?.latest == saved)
    }

    @Test func retrySavesAnInterruptedAttemptBeforeResettingTheStep() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let library = VMLibrary(root: root)
        defer { try? FileManager.default.removeItem(at: root) }
        try library.prepare()
        let stage = root.appending(path: "fixture")
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
        let selection = VMInstallerSelection(tools: [:], additionalFiles: [], onlineTools: [.commandLineTools])
        let plan = try VMSetupPlan(id: UUID(), installers: selection)
        let record = try library.publish(
            VMRecord(
                id: UUID(), name: "Retry proof", release: "27.3", build: "26C62", diskGiB: 80,
                cpuCount: 4, memoryGiB: 8, setupPlan: plan), from: stage)
        let runtime = VMRuntime(library: library, record: record)
        var progress = VMSetupProgress(plan: plan, supportsGuest: true)
        progress.claim(selection, bootID: UUID())
        try library.write(progress, to: runtime.directory.appending(path: VMSetupProgress.filename))

        try runtime.retrySavedSetup(replacing: selection)
        let history = try #require(try runtime.setupHistory()?[.commandLineTools])
        #expect(history.latest.status == .pending && history.latest.reason == .retryRequested)
        #expect(history.previousFailure?.reason == .installationInterrupted)
    }

    @Test func preservesVerifiedToolsAndPausesOnlyUnfinishedWorkAfterRestart() throws {
        let (plan, selection) = try fixture()
        var progress = VMSetupProgress(plan: plan, supportsGuest: true)
        let boot = UUID()
        progress.claim(selection, bootID: boot)
        let oldReport = GuestDeveloperToolsReport(
            jobID: UUID(), phase: .complete, results: [.init(tool: .xcode, version: "27.3")])
        progress.record(oldReport)
        #expect(progress.steps[.xcode]?.status == .waitingForGuest)
        let report = GuestDeveloperToolsReport(
            jobID: boot, phase: .failed,
            results: [.init(tool: .commandLineTools, version: "27.3"), .init(tool: .xcode, failure: "Cancelled")])
        progress.record(report)
        let data = try JSONEncoder().encode(progress)
        var reopened = try JSONDecoder().decode(VMSetupProgress.self, from: data)
        reopened.interruptTools(currentBootID: UUID())
        #expect(reopened.steps[.commandLineTools]?.status == .complete)
        #expect(reopened.steps[.xcode]?.status == .paused)
        #expect(reopened.pendingMedia(from: selection).tools.isEmpty)
        #expect(reopened.pendingMedia(from: selection).additionalFiles == selection.additionalFiles)
        reopened.retryPaused()
        #expect(Set(reopened.pendingMedia(from: selection).tools.keys) == [.xcode])
    }

    @Test func preservesPendingFirstLaunchAndRejectsUnverifiedInterruptedResults() throws {
        let (plan, selection) = try fixture()
        var progress = VMSetupProgress(plan: plan, supportsGuest: true)
        let boot = UUID()
        let installed = GuestDeveloperToolsReport.Result(
            tool: .xcode, version: "27.3", build: "27C47", needsFirstLaunch: true)
        progress.claim(selection, bootID: boot)
        progress.record(.init(jobID: boot, phase: .interrupted, results: [installed]))
        #expect(progress.steps[.xcode]?.status == .paused)
        progress.retryPaused()
        let retry = UUID()
        progress.claim(selection, bootID: retry)
        progress.record(.init(jobID: retry, phase: .complete, results: [installed]))
        progress.interruptTools(currentBootID: UUID())
        #expect(progress.steps[.xcode]?.status == .firstLaunch)
        #expect(progress.steps[.xcode]?.version == "27.3")
        #expect(progress.pendingMedia(from: selection).tools[.xcode] == nil)
    }

    @Test func incompleteXcodeSetupPreservesTheSignedBuildForGuidedRecovery() throws {
        let (plan, selection) = try fixture()
        var progress = VMSetupProgress(plan: plan, supportsGuest: true)
        let boot = UUID()
        let installed = GuestXcodeBuild(version: "27.3", build: "27C47", codeHash: String(repeating: "e", count: 40))
        let result = GuestDeveloperToolsReport.Result(
            tool: .xcode, version: installed.version, build: installed.build, needsFirstLaunch: true,
            failure: "Components incomplete", xcodeBuild: installed)
        progress.claim(selection, bootID: boot)
        progress.record(.init(jobID: boot, phase: .failed, results: [result]))
        #expect(progress.snapshot(bootID: boot).xcodeFirstLaunch?.signedXcode == installed)
        #expect(progress.pausedMedia(from: selection).tools[.xcode] == nil)
        #expect(progress.pendingMedia(from: selection).tools[.xcode] == nil)
    }

    @Test func rejectsAChangedSavedInstaller() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).dmg")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data([1]).write(to: file)
        let selection = VMInstallerSelection(tools: [.commandLineTools: file], additionalFiles: [])
        let plan = try VMSetupPlan(id: UUID(), installers: selection)
        try plan.verifySources(for: selection)
        try Data([2]).write(to: file, options: .atomic)
        #expect(throws: AgentVMError.self) { try plan.verifySources(for: selection) }
    }

    @Test func legacyAggregateVerificationFailureDoesNotCreditAnyTool() throws {
        let (plan, selection) = try fixture()
        var progress = VMSetupProgress(plan: plan, supportsGuest: true)
        let boot = UUID()
        progress.claim(selection, bootID: boot)
        progress.record(
            .init(
                jobID: boot, phase: .failed, results: [.init(tool: .commandLineTools, version: "27.3")],
                message: "The installed tools could not be verified from the guest account."))
        #expect(progress.steps[.commandLineTools]?.status == .paused)
        #expect(progress.steps[.xcode]?.status == .paused)
    }

    @Test func onlyTheBootThatMountedSavedFilesCanCompleteThem() throws {
        let (plan, selection) = try fixture()
        var progress = VMSetupProgress(plan: plan, supportsGuest: true)
        let savedBoot = UUID()
        let adHocBoot = UUID()
        progress.claim(selection, bootID: savedBoot)
        #expect(!progress.snapshot(bootID: adHocBoot, additionalFilesMounted: true).additionalFilesMounted)
        progress.completeAdditionalFiles(bootID: adHocBoot)
        #expect(progress.steps[.additionalFiles]?.status == .pending)
        #expect(progress.snapshot(bootID: savedBoot, additionalFilesMounted: true).additionalFilesMounted)
        progress.completeAdditionalFiles(bootID: savedBoot)
        #expect(progress.steps[.additionalFiles]?.status == .complete)
        #expect(progress.pendingMedia(from: selection).additionalFiles.isEmpty)
    }

    private func fixture() throws -> (VMSetupPlan, VMInstallerSelection) {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let clt = root.appending(path: "CLT.dmg")
        let xcode = root.appending(path: "Xcode.xip")
        let extras = root.appending(path: "Read Me.txt")
        for file in [clt, xcode, extras] { try Data([1]).write(to: file) }
        let selection = VMInstallerSelection(tools: [.commandLineTools: clt, .xcode: xcode], additionalFiles: [extras])
        return (try VMSetupPlan(id: UUID(), installers: selection), selection)
    }
}
