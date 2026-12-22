import Foundation
import Testing

@testable import AgentVM

struct VMBaseUpgradeTests {
    @Test func delayedCodexTransferKeepsItsJobUntilAnExactReceiptAndJournalCommit() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let library = VMLibrary(root: root)
        defer { try? FileManager.default.removeItem(at: root) }
        try library.prepare()
        let original = vm(pinnedTo: revision(named: "Original base"))
        var replacement = vm(pinnedTo: revision(named: "New base"))
        replacement.name = "Replacement"
        replacement.upgradeSourceVMID = original.id
        replacement.copyCodexOnUpgrade = true
        for record in [original, replacement] {
            let directory = library.instance(record.id)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            try library.write(record, to: directory.appending(path: "vm.json"))
        }
        let runtime = VMRuntime(library: library, record: original)
        let boot = VMBoot(id: UUID(), networkConnected: false)
        let session = runtime.session(boot.id)
        try FileManager.default.createDirectory(at: session, withIntermediateDirectories: false)
        let leases = try [VMFileLock(at: runtime.lock), VMFileLock(at: session.appending(path: "session.lock"))]
        defer { for lease in leases { lease.release() } }
        try library.write(boot, to: runtime.statusFile)
        let migration = VMCodexMigration(library: library, replacement: replacement)
        try migration.queue(.export, on: runtime, boot: boot)
        let command = session.appending(path: VMCodexMigration.command)
        let stale = try GuestCodexMigration.read(GuestCodexMigration.Request.self, at: command)
        try VMCodexMigration.Job.accept(stale, runtime: runtime, boot: boot).finish(.failed)
        let commandLease = try VMFileLock(at: session.appending(path: "codex-command.lock"))
        #expect(throws: (any Error).self) { try migration.queue(.export, on: runtime, boot: boot) }
        #expect(try GuestCodexMigration.read(GuestCodexMigration.Request.self, at: command) == stale)
        let previous = migration.phase(records: [original, replacement], boots: [original.id: boot])
        #expect(previous == .pending(.export, .failed))
        commandLease.release()

        try migration.queue(.export, on: runtime, boot: boot)
        let request = try GuestCodexMigration.read(GuestCodexMigration.Request.self, at: command)
        #expect(request.id != stale.id)
        #expect(request.canRecover)
        let job = try VMCodexMigration.Job.accept(request, runtime: runtime, boot: boot)
        let queuing = try VMFileLock(at: migration.lock)
        #expect(throws: (any Error).self) { try job.rejectAdmission(consuming: command) }
        queuing.release()
        #expect(FileManager.default.fileExists(atPath: command.path))
        let receipt = job.results.appending(path: GuestCodexMigration.receiptName)
        try Data().write(to: job.results.appending(path: GuestCodexMigration.claimName))
        try Data("unreadable response".utf8).write(to: receipt)
        var unmounts = 0

        #expect(job.update(deadline: .now) { unmounts += 1 } == .waitingForGuest)
        let waiting = migration.phase(records: [original, replacement], boots: [original.id: boot])
        #expect(waiting == .waitingForGuest(.export))
        #expect(throws: AgentVMError.self) { try migration.skip() }
        #expect(throws: AgentVMError.self) { try migration.queue(.export, on: runtime, boot: boot) }
        #expect(FileManager.default.fileExists(atPath: job.data.path))
        #expect(unmounts == 0)

        try GuestCodexMigration.write(GuestCodexMigration.Receipt(request: request, outcome: .complete), to: receipt)
        let payload = job.data.appending(path: GuestCodexMigration.payloadName)
        #expect(job.update(deadline: nil) { unmounts += 1 } == .working)
        try GuestCodexMigration.makeDirectory(payload)
        let catalog = try VMFileLock(at: migration.lock)
        #expect(job.update(deadline: nil) { unmounts += 1 } == .working)
        catalog.release()
        #expect(unmounts == 0)

        let finished = job.update(deadline: nil) {
            unmounts += 1
            #expect(FileManager.default.fileExists(atPath: receipt.path))
        }
        #expect(finished == .finished && unmounts == 1)
        #expect(!FileManager.default.fileExists(atPath: job.directory.path))
        #expect(FileManager.default.fileExists(atPath: payload.path))
        #expect(FileManager.default.fileExists(atPath: command.path))
        #expect(throws: AgentVMError.self) { try VMCodexMigration.Job.accept(request, runtime: runtime, boot: boot) }
        #expect(!FileManager.default.fileExists(atPath: command.path))
        let next = migration.phase(records: [original, replacement], boots: [original.id: boot])
        #expect(next == .pending(.import, nil))

        let destination = VMRuntime(library: library, record: replacement)
        func queueImportOnNewBoot() throws -> GuestCodexMigration.Request {
            let boot = VMBoot(id: UUID(), networkConnected: false)
            let session = destination.session(boot.id)
            try FileManager.default.createDirectory(at: session, withIntermediateDirectories: false)
            let runner = try VMFileLock(at: destination.lock)
            defer { runner.release() }
            let active = try VMFileLock(at: session.appending(path: "session.lock"))
            defer { active.release() }
            try library.write(boot, to: destination.statusFile)
            try migration.queue(.import, on: destination, boot: boot)
            return try GuestCodexMigration.read(
                GuestCodexMigration.Request.self, at: session.appending(path: VMCodexMigration.command))
        }
        let firstImport = try queueImportOnNewBoot()
        let secondImport = try queueImportOnNewBoot()
        let thirdImport = try queueImportOnNewBoot()
        #expect(secondImport.id != firstImport.id && secondImport.boot != firstImport.boot)
        #expect(secondImport.importOrigin == firstImport.stagingOrigin)
        #expect(thirdImport.importOrigin == firstImport.stagingOrigin)
    }

    @Test func choosesCurrentRevisionsAndPrefersThePinnedFamily() throws {
        let first = revision(named: "Work")
        let second = revision(named: "Work", after: first)
        let current = revision(named: "Work", after: second)
        let other = revision(named: "Alternate")
        let versions = [first, second, current, other]
        let original = vm(pinnedTo: second)

        let upgrade = try #require(VMBaseUpgrade(source: original, revisions: versions))
        #expect(upgrade.original == second)
        #expect(upgrade.targets == [current, other])
        #expect(!VMBaseUpgrade.permits(first, insteadOf: second))
        let newer = try #require(VMBaseUpgrade(source: vm(pinnedTo: current), revisions: versions))
        #expect(newer.targets == [other])
    }

    @Test func includesExistingSharesAndLegacyStartupNetworkInReplacementDefaults() throws {
        var original = vm(pinnedTo: revision(named: "Work"))
        let shared = try VMSharedFolder(
            directory: FileManager.default.temporaryDirectory, name: "Workspace", readOnly: false)
        original.sharedFolders = [shared]
        let options = VMCloneOptions(upgrading: original)
        #expect(options.cpuCount == original.cpuCount && options.memoryGiB == original.memoryGiB)
        #expect(options.sharedFolders == [shared])
        #expect(options.networkOnStart)
        original.networkOnStart = false
        #expect(!VMCloneOptions(upgrading: original).networkOnStart)
    }

    @MainActor @Test func rejectsAStaleTargetAndAChangedOrRunningOriginalBeforeStaging() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let library = VMLibrary(root: root)
        defer { try? FileManager.default.removeItem(at: root) }
        try library.prepare()
        let first = revision(named: "Work")
        let prior = revision(named: "Work", after: first)
        let current = revision(named: "Work", after: prior)
        for base in [first, prior, current] {
            let directory = VMBaseStore(library: library).directory(base.id)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            try library.write(base, to: directory.appending(path: "base.json"))
        }
        let original = vm(pinnedTo: first)
        let runtime = VMRuntime(library: library, record: original)
        try FileManager.default.createDirectory(at: runtime.directory, withIntermediateDirectories: false)
        try library.write(original, to: runtime.directory.appending(path: "vm.json"))
        let store = VMCloneStore(library: library)
        var options = VMCloneOptions(upgrading: original)
        options.name = "Replacement"

        let stale = await #expect(throws: AgentVMError.self) {
            try await store.prepareUpgrade(from: original, to: prior, options: options)
        }
        #expect(stale?.message == "Select the current base revision and try again.")

        let lock = try VMFileLock(at: runtime.lock)
        let running = await #expect(throws: AgentVMError.self) {
            try await store.prepareUpgrade(from: original, to: current, options: options)
        }
        lock.release()
        #expect(running?.message == "Shut down this VM before preparing its replacement.")

        var changed = original
        changed.name = "Renamed original"
        try library.write(changed, to: runtime.directory.appending(path: "vm.json"))
        let outdated = await #expect(throws: AgentVMError.self) {
            try await store.prepareUpgrade(from: original, to: current, options: options)
        }
        #expect(outdated?.message == "This VM’s settings changed. Select it again to continue.")
        #expect(try library.records() == [changed])
    }

    private func vm(pinnedTo base: VMBaseRevision) -> VMRecord {
        .init(
            id: UUID(), name: "Original", release: base.release, build: base.build, diskGiB: base.diskGiB,
            cpuCount: 5, memoryGiB: 10, baseRevisionID: base.id)
    }

    private func revision(named name: String, after previous: VMBaseRevision? = nil) -> VMBaseRevision {
        .init(
            id: UUID(), name: name, sourceVMID: UUID(), release: "27.3", build: "26C62", diskGiB: 64,
            cpuCount: 4, memoryGiB: 8,
            lineage: previous.map { .init(familyID: $0.familyID, predecessorID: $0.id, number: $0.number + 1) })
    }
}
