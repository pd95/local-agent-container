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

    @Test func keepsSavedFileFailuresThroughRetry() throws {
        let (plan, selection) = try fixture()
        var progress = VMSetupProgress(plan: plan, supportsGuest: true)
        let beforeFailure = progress
        let failedAt = Date(timeIntervalSince1970: 100)
        progress.pauseMedia()
        progress.recordHistory(since: beforeFailure, at: failedAt, reason: .savedMediaUnavailable)
        let failure = try #require(progress.history?[.additionalFiles]?.latest)
        #expect(failure.status == .paused && failure.date == failedAt)
        let failed = progress
        progress.retryPausedFiles()
        progress.recordHistory(since: failed, at: failedAt + 1, reason: .retryRequested)
        let retry = progress
        let boot = UUID()
        progress.claim(selection, bootID: boot)
        progress.completeAdditionalFiles(bootID: boot)
        progress.recordHistory(since: retry, at: failedAt + 2)
        let reopened = try JSONDecoder().decode(VMSetupProgress.self, from: JSONEncoder().encode(progress))
        #expect(reopened.history?[.additionalFiles]?.latest.status == .complete)
        #expect(reopened.history?[.additionalFiles]?.previousFailure == failure)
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

    @Test func rejectsLegacyToolRetryWithoutChangingSavedProgress() throws {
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

        let saved = runtime.directory.appending(path: VMSetupProgress.filename)
        let before = try Data(contentsOf: saved)
        #expect(throws: AgentVMError.self) { try runtime.retrySavedSetup(replacing: selection) }
        #expect(try Data(contentsOf: saved) == before)
    }

    @Test func rejectsAChangedSavedFile() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).dmg")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data([1]).write(to: file)
        let selection = VMInstallerSelection(tools: [:], additionalFiles: [file])
        let plan = try VMSetupPlan(id: UUID(), installers: selection)
        try plan.verifySources(for: selection)
        try Data([2]).write(to: file, options: .atomic)
        #expect(throws: AgentVMError.self) { try plan.verifySources(for: selection) }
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
        let extras = root.appending(path: "Read Me.txt")
        try Data([1]).write(to: extras)
        let selection = VMInstallerSelection(tools: [:], additionalFiles: [extras])
        return (try VMSetupPlan(id: UUID(), installers: selection), selection)
    }
}
