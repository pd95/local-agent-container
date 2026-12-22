import AppKit
import Darwin
import Foundation
import SwiftUI
import Testing

@testable import AgentVM

@Suite(.serialized)
@MainActor
struct VMSetupDetailsProofTests {
    private struct Cue: Codable {
        let vm: String
        let pid: Int32
        var window: String?
        var bootID: UUID?
    }

    private nonisolated static let enabled = ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "keychain"
    private let cue = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: ".build/setup-details-proof-state.json")
    private let vmName = "AgentVM Proof — Setup Details"

    @Test(.enabled(if: VMSetupDetailsProofTests.enabled))
    func preparesSetupDetailsAfterSavedMediaFailure() async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let account = VMGuestAccount(
            fullName: "Setup Details Proof", username: "setupdetailsproof", installGuestAutomatically: true)
        let (work, leases) = try await seed.workingCopy(for: .setupDetails, guestAccount: account)
        defer { for lease in leases.reversed() { lease.release() } }
        let checkpoint = try #require(try work.reservation())
        var record = try #require(try work.preparedVM(matching: checkpoint))
        let source = VMRuntime(library: work.library, record: record)
        let progress = RestoreProofProgress()
        progress.title = "Preparing the Setup Details proof…"
        progress.detail = "Using a disposable copy of the saved guest."
        progress.show()
        defer { progress.close() }
        _ = try await VMGuestSetupCoordinator(runtime: source).runAutomaticSetup(
            password: UUID().uuidString + "aA7!", until: .retired
        ) { progress.title = $0.rawValue }
        progress.close()
        let journal = try #require(try source.readGuestSetupJournal())
        try #require(journal.provesRetirement && source.hasCleanShutdown(bootID: journal.request.bootID))
        let missing = work.library.root.appending(path: "Original Proof File.txt")
        try Data("Original media for the disposable setup plan.".utf8).write(to: missing, options: .withoutOverwriting)
        let plan = try VMSetupPlan(id: UUID(), installers: .init(tools: [:], additionalFiles: [missing]))
        do {
            let stopped = try source.lockStoppedRecord(busy: "The Setup Details proof seed is running.")
            defer { for lease in stopped.reversed() { lease.release() } }
            record.name = vmName
            record.guestAccount = nil
            record.networkOnStart = false
            record.setupPlan = plan
            try work.library.write(record, to: source.directory.appending(path: "vm.json"))
            let setup = VMSetupProgress(plan: plan, supportsGuest: true)
            try work.library.write(setup, to: source.directory.appending(path: VMSetupProgress.filename))
        }
        try FileManager.default.removeItem(at: missing)
        let runtime = VMRuntime(library: work.library, record: record)
        let staged = try await runtime.stageSavedSetup(bootID: UUID(), requirement: .normal)
        try #require(staged == nil && runtime.status() == nil)
        try #require(try runtime.setupHistory()?[.additionalFiles]?.latest.reason == .savedMediaUnavailable)
    }

    @Test(.enabled(if: VMSetupDetailsProofTests.enabled))
    func opensStoppedSetupDetailsAfterSavedMediaFailure() async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let (_, _, runtime) = try openProof(seed)
        try #require(try runtime.setupHistory()?[.additionalFiles]?.latest.reason == .savedMediaUnavailable)
        try await showManager(runtime, title: "AgentVM Setup Details Failure Proof")
    }

    @Test(.enabled(if: VMSetupDetailsProofTests.enabled))
    func startsRetryWithReplacementFilesFromTheSavedProofVM() async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let (work, _, runtime) = try openProof(seed)
        let replacement = work.library.root.appending(path: "Replacement Proof File.txt")
        try Data("Replacement media for the disposable setup plan.".utf8).write(
            to: replacement, options: .withoutOverwriting)
        try runtime.retrySavedSetup(replacing: .init(tools: [:], additionalFiles: [replacement]))
        try #require(try runtime.setupHistory()?[.additionalFiles]?.previousFailure?.reason == .savedMediaUnavailable)
        let bootID = UUID()
        _ = try #require(try await runtime.stageSavedSetup(bootID: bootID, requirement: .normal))
        let process = try runtime.spawn(bootID: bootID, showConsole: true, offline: true, developerTools: true)
        _ = try await runtime.waitForBoot(process, id: bootID)
        let deadline = ContinuousClock.now + .seconds(45)
        while process.isRunning, ContinuousClock.now < deadline {
            if let boot = runtime.status(), boot.id == bootID, boot.guestIsConnected(),
                boot.additionalInstallerFiles == true
            {
                try #require(!boot.networkConnected)
                try work.library.write(Cue(vm: vmName, pid: process.processIdentifier, bootID: bootID), to: cue)
                return
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw AgentVMError("AgentVM-Guest did not connect with the replacement files.")
    }

    @Test(.enabled(if: VMSetupDetailsProofTests.enabled))
    func showsCompletedRetryAndPreviousFailureAfterShutdown() async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let (work, checkpoint, runtime) = try openProof(seed)
        let finished = try work.library.read(Cue.self, from: cue)
        let bootID = try #require(finished.bootID)
        try #require(finished.vm == vmName && runtime.hasCleanShutdown(bootID: bootID))
        let entry = try #require(try runtime.setupHistory()?[.additionalFiles])
        try #require(entry.latest.status == .complete && entry.previousFailure?.reason == .savedMediaUnavailable)
        try await showManager(runtime, title: "AgentVM Setup Details Retry Proof")
        try work.removeVerifiedLibrary(matching: checkpoint)
    }

    private func openProof(_ seed: AssistedRestoreCheckpoint) throws -> (
        AssistedRestoreCheckpoint, AssistedRestoreCheckpoint.Record, VMRuntime
    ) {
        let work = try seed.openOwnedWorkspace(.setupDetails)
        let checkpoint = try #require(try work.reservation())
        let record = try #require(try work.preparedVM(matching: checkpoint))
        try #require(record.name == vmName && record.setupPlan != nil)
        return (work, checkpoint, VMRuntime(library: work.library, record: record))
    }

    private func showManager(_ runtime: VMRuntime, title: String) async throws {
        let model = ManagerModel(library: runtime.library)
        model.reload()
        model.selection = runtime.record.id
        let window = NSWindow(contentViewController: NSHostingController(rootView: ManagerView(model: model)))
        window.title = title
        window.setContentSize(NSSize(width: 840, height: 630))
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        defer { window.close() }
        try runtime.library.write(Cue(vm: vmName, pid: getpid(), window: title), to: cue)
        defer { try? FileManager.default.removeItem(at: cue) }
        let deadline = ContinuousClock.now + .seconds(140)
        while window.isVisible, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(200))
        }
        try #require(!window.isVisible, "Close the Setup Details proof window after verifying the screenshots.")
    }
}
