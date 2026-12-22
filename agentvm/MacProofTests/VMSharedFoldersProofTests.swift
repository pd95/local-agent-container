import AppKit
import Darwin
import Foundation
import SwiftUI
import Testing

@testable import AgentVM

@MainActor
struct VMSharedFoldersProofTests {
    private struct Cue: Encodable {
        let readOnly: String
        let writable: String
        let managerPID: Int32
        let consolePID: Int32?
    }

    private let cueURL = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: ".build/shared-folders-proof.json")
    private let vmName = "Shared Folders Proof"

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "automatic-guest"))
    func savesSettingsInManagerAndReceivesAWriteFromTheOfflineGuest() async throws {
        // Leave time for the runner to exit cleanly and remove the proof VM before the test times out.
        let deadline = ContinuousClock.now + .seconds(230)
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        guard unlink(cueURL.path) == 0 || errno == ENOENT else { throw AgentVMError("Could not clear the proof cue.") }
        defer { _ = unlink(cueURL.path) }
        let progress = RestoreProofProgress()
        progress.title = "Preparing the Shared Folders proof…"
        progress.detail = "Using a disposable copy of the saved guest."
        progress.show()
        defer { progress.close() }
        let account = VMGuestAccount(
            fullName: "Shared Folders Proof", username: "shareproof", installGuestAutomatically: true)
        let (work, leases) = try await seed.workingCopy(for: .settings, guestAccount: account)
        defer { for lease in leases.reversed() { lease.release() } }
        let checkpoint = try #require(try work.reservation())
        let source = try #require(try work.preparedVM(matching: checkpoint))
        let runtime = VMRuntime(library: work.library, record: source)
        do {
            _ = try await VMGuestSetupCoordinator(runtime: runtime).runAutomaticSetup(
                password: UUID().uuidString + "aA7!", until: .retired
            ) { progress.title = $0.rawValue }
            let record = try prepareOrdinaryVM(runtime)
            progress.close()
            try await verifyEditorAndShares(library: work.library, record: record, deadline: deadline)
        } catch {
            try work.removeVerifiedLibrary(matching: checkpoint)
            throw error
        }
        try work.removeVerifiedLibrary(matching: checkpoint)
    }

    private func prepareOrdinaryVM(_ runtime: VMRuntime) throws -> VMRecord {
        let locks = try runtime.lockStoppedRecord(busy: "The disposable VM is still running.")
        defer { for lock in locks.reversed() { lock.release() } }
        let journal = try #require(try runtime.readGuestSetupJournal())
        try #require(journal.provesRetirement && runtime.hasCleanShutdown(bootID: journal.request.bootID))
        var record = runtime.record
        record.name = vmName
        record.guestAccount = nil
        record.networkOnStart = false
        try runtime.library.write(record, to: runtime.directory.appending(path: "vm.json"))
        return record
    }

    private func verifyEditorAndShares(
        library: VMLibrary, record: VMRecord, deadline: ContinuousClock.Instant
    ) async throws {
        let readOnly = try createHostShare("Read Only Proof", in: library)
        let writable = try createHostShare("Read Write Proof", in: library)
        let window = NSWindow(contentViewController: NSHostingController(rootView: ManagerView(library: library)))
        window.title = "AgentVM Settings Proof"
        window.setContentSize(NSSize(width: 900, height: 670))
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        defer { window.close() }
        let managerCue = Cue(readOnly: readOnly.path, writable: writable.path, managerPID: getpid(), consolePID: nil)
        try library.write(managerCue, to: cueURL)

        let updated = try await waitForSettings(library: library, record: record, deadline: deadline)
        let folders = try #require(updated.sharedFolders)
        #expect(folders.map(\.name) == ["Read Only Proof", "Read Write Proof"])
        #expect(folders.map(\.readOnly) == [true, false])
        #expect(folders.map(\.path) == [readOnly.path, writable.path])
        let runtime = VMRuntime(library: library, record: updated)
        let bootID = UUID()
        let process = try runtime.spawn(bootID: bootID, showConsole: true)
        do {
            let boot = try await runtime.waitForBoot(process, id: bootID)
            try #require(!boot.networkConnected)
            let cue = Cue(
                readOnly: readOnly.path, writable: writable.path, managerPID: getpid(),
                consolePID: process.processIdentifier)
            try library.write(cue, to: cueURL)
            let files = FileManager.default
            while process.isRunning, ContinuousClock.now < deadline,
                try files.contentsOfDirectory(atPath: writable.path) == ["Host Marker.txt"]
            {
                try await Task.sleep(for: .milliseconds(200))
            }
            let received = try files.contentsOfDirectory(atPath: writable.path).sorted()
            try #require(received == ["Host Marker.txt", "untitled folder"])
            try #require(try files.contentsOfDirectory(atPath: readOnly.path) == ["Host Marker.txt"])
        } catch {
            try await VMGuestSetupCoordinator.stopOwnedRunner(process)
            throw error
        }
        try await VMGuestSetupCoordinator.stopOwnedRunner(process)
    }

    private func waitForSettings(
        library: VMLibrary, record: VMRecord, deadline: ContinuousClock.Instant
    ) async throws -> VMRecord {
        while ContinuousClock.now < deadline {
            if let changed = try library.records().first(where: { $0.id == record.id }),
                changed.sharedFolders?.count == 2,
                changed.cpuCount != record.cpuCount || changed.memoryGiB != record.memoryGiB
            {
                return changed
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw AgentVMError("The disposable Manager did not save both shares and a resource change.")
    }

    private func createHostShare(_ name: String, in library: VMLibrary) throws -> URL {
        let url = library.root.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        try Data("Proof marker\n".utf8).write(to: url.appending(path: "Host Marker.txt"))
        return url
    }
}
