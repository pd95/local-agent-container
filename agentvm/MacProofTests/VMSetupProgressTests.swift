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
