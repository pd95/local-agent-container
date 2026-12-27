import DiskImageKit
import Foundation
import Testing

@testable import AgentVM

struct BaseStoreTests {
    @Test func onlyVerifiedNeverOnTheExactCleanSourceReachesTheBase() throws {
        try withSource { source in
            var record = source.record
            record.unattendedUse = .configured
            try source.library.write(record, to: source.directory.appending(path: "vm.json"))
            let runtime = VMRuntime(library: source.library, record: record)
            let store = VMBaseStore(library: source.library)
            let login = GuestSessionSettings.Login(user: 501, accountID: UUID())
            try runtime.recordCleanShutdown(bootID: UUID())
            #expect(try store.save(source: record, name: "Unknown").verifiedNever == nil)
            try runtime.recordCleanShutdown(bootID: UUID(), verifiedNever: login)
            let base = try store.save(source: record, name: "Verified")
            #expect(try store.snapshot(base.id).verifiedNever == login)
            record.unattendedUse = .keptCurrent
            try source.library.write(record, to: source.directory.appending(path: "vm.json"))
            #expect(try store.save(source: record, name: "Kept").verifiedNever == nil)
            try runtime.clearCleanShutdown()
            #expect(runtime.verifiedNeverAtShutdown() == nil)
        }
    }

    @Test func waitsForTheSelectedBootsCleanReceipt() async throws {
        let runtime = try makeSource()
        defer { try? FileManager.default.removeItem(at: runtime.library.root) }
        let boot = UUID()
        try runtime.recordCleanShutdown(bootID: boot)
        let lease = try VMFileLock(at: runtime.lock)
        await #expect(throws: AgentVMError.self) {
            try await runtime.waitForCleanShutdown(bootID: boot, timeout: .milliseconds(20))
        }
        lease.release()
        try await runtime.waitForCleanShutdown(bootID: boot)
        await #expect(throws: AgentVMError.self) { try await runtime.waitForCleanShutdown(bootID: UUID()) }
        try runtime.clearCleanShutdown()
        await #expect(throws: AgentVMError.self) { try await runtime.waitForCleanShutdown(bootID: boot) }
    }

    @Test func savesAnIndependentReadOnlyBaseAndLeavesTheSource() throws {
        try withSource { runtime in
            let store = VMBaseStore(library: runtime.library)
            try runtime.recordCleanShutdown(bootID: UUID())
            let source = runtime.directory.appending(path: "software.json")
            let inventory = GuestSoftwareInventory(
                observedAt: Date(), entries: [.init(id: "codex", name: "Codex CLI", version: "0.172.0")])
            try runtime.library.write(inventory, to: source)
            let base = try store.save(source: runtime.record, name: "Reusable")
            try runtime.library.write(GuestSoftwareInventory(observedAt: Date(), entries: []), to: source)
            #expect(try store.snapshot(base.id).software == inventory)
            #expect(base.sourceVMID == runtime.record.id)
            #expect(try runtime.library.records() == [runtime.record])
            #expect(try store.revisions() == [base])

            let baseDisk = store.directory(base.id).appending(path: "disk.asif")
            let permissions = try FileManager.default.attributesOfItem(atPath: baseDisk.path)[.posixPermissions]
            #expect(permissions as? NSNumber == 0o400)
            let original = try DiskImage(opening: .open(url: runtime.directory.appending(path: "disk.asif")))
            try original.truncate(blockCount: 4 << 20)
            let snapshot = try DiskImage(opening: .open(url: baseDisk, mode: .readOnly))
            #expect(snapshot.size == (1 << 30))
            #expect(original.size == (2 << 30))
            #expect(!runtime.hasCleanShutdown())
        }
    }

    @Test func rejectsMissingStaleOrBusyShutdownReceipts() throws {
        try withSource { runtime in
            let store = VMBaseStore(library: runtime.library)
            #expect(throws: AgentVMError.self) { try store.save(source: runtime.record, name: "Missing") }
            try runtime.recordCleanShutdown(bootID: UUID())
            let timedOutRunner = try VMFileLock(at: runtime.lock)
            #expect(throws: AgentVMError.self) { try store.save(source: runtime.record, name: "Running") }
            timedOutRunner.release()
            try runtime.clearCleanShutdown()
            #expect(!runtime.hasCleanShutdown())
            try runtime.recordCleanShutdown(bootID: UUID())
            try Data("new identity".utf8).write(to: runtime.directory.appending(path: "identity"), options: .atomic)
            #expect(throws: AgentVMError.self) { try store.save(source: runtime.record, name: "Replaced") }
            #expect(try store.revisions().isEmpty)
        }
    }

    @Test func rejectsDuplicateNamesAndClearsPartialCopies() throws {
        try withSource { runtime in
            let library = runtime.library
            let store = VMBaseStore(library: library)
            try runtime.recordCleanShutdown(bootID: UUID())
            let original = try store.save(source: runtime.record, name: "Reusable")
            #expect(throws: AgentVMError.self) { try store.save(source: runtime.record, name: "REUSABLE") }
            let invalidSource = VMRecord(
                id: runtime.record.id, name: runtime.record.name, release: "27.3", build: "proof",
                diskGiB: 2, cpuCount: 4, memoryGiB: 8)
            try library.write(invalidSource, to: runtime.directory.appending(path: "vm.json"))
            #expect(throws: AgentVMError.self) { try store.save(source: invalidSource, name: "Invalid Capacity") }
            #expect(try store.revisions() == [original])
            let directories = try FileManager.default.contentsOfDirectory(atPath: library.basesDirectory.path)
            #expect(directories == [original.id.uuidString])
        }
    }

    @MainActor @Test func rejectsAnUnknownRevisionAndUnderprovisionedLegacyBase() async throws {
        let runtime = try makeSource()
        let library = runtime.library
        defer { try? FileManager.default.removeItem(at: library.root) }
        let bases = VMBaseStore(library: library)
        try runtime.recordCleanShutdown(bootID: UUID())
        let base = try bases.save(source: runtime.record, name: "Legacy")
        #expect(base.minimumResources == nil)
        let clones = VMCloneStore(library: library)
        let missing = VMBaseRevision(
            id: UUID(), name: base.name, sourceVMID: base.sourceVMID, release: base.release, build: base.build,
            diskGiB: base.diskGiB, cpuCount: base.cpuCount, memoryGiB: base.memoryGiB)
        await #expect(throws: AgentVMError.self) {
            try await clones.createVM(from: missing, options: .init(base: missing))
        }
        var options = VMCloneOptions(base: base)
        options.memoryGiB -= 1
        await #expect(throws: AgentVMError.self) {
            try await clones.createVM(from: base, options: options)
        }
        #expect(try library.records() == [runtime.record])
        let entries = try FileManager.default.contentsOfDirectory(atPath: library.root.path)
        #expect(!entries.contains { $0.hasPrefix(".cloning-") })
    }

    @Test func stacksAWritableOverlayOverAnUnchangedBase() throws {
        try withSource { runtime in
            let library = runtime.library
            let bases = VMBaseStore(library: library)
            try runtime.recordCleanShutdown(bootID: UUID())
            let revision = try bases.save(source: runtime.record, name: "Reusable")
            let baseURL = bases.directory(revision.id).appending(path: "disk.asif")
            let baseIdentity = try VMFileIdentity(of: baseURL)
            let overlayURL = library.root.appending(path: "clone-overlay.asif")
            try VMCloneStore.createOverlay(at: overlayURL, baseDisk: baseURL, capacity: revision.diskGiB)
            let stack = try VMCloneStore.openStack(at: overlayURL, baseDisk: baseURL)
            let layers = stack.layers
            #expect(layers.count == 2)
            #expect(layers.last?.layerType == .overlay)
            #expect(layers.last?.parentUUID == layers.first?.layerUUID)
            #expect(stack.size == (1 << 30))
            #expect(try VMFileIdentity(of: baseURL) == baseIdentity)
        }
    }

    @Test func publishesAStandaloneRevisionAndPreservesThePreviouslyPinnedDisk() throws {
        try withSource { original in
            let library = original.library
            let store = VMBaseStore(library: library)
            try original.recordCleanShutdown(bootID: UUID())
            let base = try store.save(source: original.record, name: "Reusable")
            let firstDisk = store.directory(base.id).appending(path: "disk.asif")
            let firstIdentity = try VMFileIdentity(of: firstDisk)
            let oldOverlay = library.root.appending(path: "old-overlay.asif")
            try VMCloneStore.createOverlay(at: oldOverlay, baseDisk: firstDisk, capacity: base.diskGiB)
            let refresh = try makeRefresh(of: base, in: library)
            try refresh.recordCleanShutdown(bootID: UUID())

            let next = try store.saveRevision(source: refresh.record, replacing: base)
            #expect(next.name == base.name)
            #expect(next.number == 2 && next.familyID == base.id && next.lineage?.predecessorID == base.id)
            #expect(try store.currentRevisions() == [next])
            #expect(try store.revision(base.id) == base)
            #expect(try VMFileIdentity(of: firstDisk) == firstIdentity)
            let completed = try #require(try library.records().first { $0.id == refresh.record.id })
            #expect(completed.refreshSourceRevisionID == nil)

            let newDisk = store.directory(next.id).appending(path: "disk.asif")
            #expect(try VMFileIdentity(of: newDisk).inode != firstIdentity.inode)
            let newOverlay = library.root.appending(path: "new-overlay.asif")
            try VMCloneStore.createOverlay(at: newOverlay, baseDisk: newDisk, capacity: next.diskGiB)
            let previous = try VMCloneStore.openStack(at: oldOverlay, baseDisk: firstDisk)
            let current = try VMCloneStore.openStack(at: newOverlay, baseDisk: newDisk)
            #expect(previous.size == current.size)
            #expect(throws: AgentVMError.self) { try store.saveRevision(source: refresh.record, replacing: base) }
        }
    }

    @Test func savesARefreshOfAHistoricalRevisionAsANewIndependentBase() throws {
        try withSource { original in
            let library = original.library
            let store = VMBaseStore(library: library)
            try original.recordCleanShutdown(bootID: UUID())
            let base = try store.save(source: original.record, name: "Original")
            let revisionDraft = try makeRefresh(of: base, in: library)
            try revisionDraft.recordCleanShutdown(bootID: UUID())
            let current = try store.saveRevision(source: revisionDraft.record, replacing: base)

            let forkDraft = try makeRefresh(of: base, in: library)
            #expect(throws: AgentVMError.self) { try store.save(source: forkDraft.record, name: "Fork") }
            try forkDraft.recordCleanShutdown(bootID: UUID())
            #expect(throws: AgentVMError.self) { try store.saveRevision(source: forkDraft.record, replacing: base) }
            let fork = try store.save(source: forkDraft.record, name: "Fork")
            #expect(fork.number == 1 && fork.familyID == fork.id && fork.lineage == nil)
            #expect(fork.originRevisionID == base.id && fork.sourceVMID == forkDraft.record.id)
            #expect(try store.currentRevisions().map(\.id) == [fork.id, current.id])
            let completed = try #require(try library.records().first { $0.id == forkDraft.record.id })
            #expect(completed.isCloneSource && completed.baseRevisionID == nil)

            let fakeTrash = library.root.appending(path: "trashed-origin")
            let trash = VMLibraryTrash(library: library) { source in
                try FileManager.default.moveItem(at: source, to: fakeTrash)
                return fakeTrash
            }
            try trash.move(trash.candidate(for: .base(base, scope: .revision)))
            #expect(try store.revision(fork.id) == fork)
            let forkDisk = store.directory(fork.id).appending(path: "disk.asif")
            #expect(try DiskImage(opening: .open(url: forkDisk, mode: .readOnly)).size == (1 << 30))
        }
    }

    @Test func publishedForkRepairsAnInterruptedRefreshInsteadOfSavingItTwice() throws {
        try withSource { original in
            let library = original.library
            let store = VMBaseStore(library: library)
            try original.recordCleanShutdown(bootID: UUID())
            let base = try store.save(source: original.record, name: "Original")
            let draft = try makeRefresh(of: base, in: library)
            try draft.recordCleanShutdown(bootID: UUID())
            let fork = try store.save(source: draft.record, name: "Fork")
            let recordFile = draft.directory.appending(path: "vm.json")

            try library.write(draft.record, to: recordFile)
            let revisions = try store.revisions()
            #expect(VMBaseStore.publishedRevision(from: draft.record, in: revisions) == fork)
            let recovered = try store.recoverPublishedRefresh(draft.record, in: revisions)
            #expect(recovered.isCloneSource)

            try library.write(draft.record, to: recordFile)
            #expect(throws: AgentVMError.self) { try store.save(source: draft.record, name: "Duplicate") }
            #expect(try library.read(VMRecord.self, from: recordFile) == recovered)
            #expect(try store.revisions() == revisions)
        }
    }

    @Test func rejectsUnfinishedLegacyRefreshWithEmptyQueueAndCleanShutdown() throws {
        try withSource { original in
            let library = original.library
            let store = VMBaseStore(library: library)
            try original.recordCleanShutdown(bootID: UUID())
            let base = try store.save(source: original.record, name: "Reusable")
            let refresh = try makeRefresh(of: base, in: library)
            try refresh.recordCleanShutdown(bootID: UUID())
            let queue = try refresh.installationQueue.read()
            #expect(queue.jobs.isEmpty && queue.revision == refresh.record.id)
            var progress = try #require(try refresh.readRefreshProgress())
            progress.unresolvedTools = [.commandLineTools]
            try refresh.writeRefreshProgress(progress)
            #expect(throws: AgentVMError.self) { try store.saveRevision(source: refresh.record, replacing: base) }
            progress.unresolvedTools = []
            progress.pendingXcode = .init(version: "27.3", build: "27C47")
            try refresh.writeRefreshProgress(progress)
            #expect(throws: AgentVMError.self) { try store.save(source: refresh.record, name: "Fork") }
            #expect(try store.currentRevisions() == [base])
        }
    }

    @Test func pendingRefreshProtectsItsPredecessorAndRequiresACleanShutdown() throws {
        try withSource { original in
            let library = original.library
            let store = VMBaseStore(library: library)
            try original.recordCleanShutdown(bootID: UUID())
            let base = try store.save(source: original.record, name: "Reusable")
            let refresh = try makeRefresh(of: base, in: library)
            let trash = VMLibraryTrash(library: library) { _ in
                Issue.record("Unexpected removal")
                return nil
            }
            let removal = try trash.candidate(for: .base(base))
            #expect(throws: AgentVMError.self) { try trash.move(removal) }
            #expect(throws: AgentVMError.self) { try store.saveRevision(source: refresh.record, replacing: base) }
            #expect(try store.currentRevisions() == [base])
        }
    }

    @MainActor @Test func refusesNewClonesAndTestRunsFromAStaleRevision() async throws {
        let original = try makeSource()
        let library = original.library
        defer { try? FileManager.default.removeItem(at: library.root) }
        let store = VMBaseStore(library: library)
        try original.recordCleanShutdown(bootID: UUID())
        let first = try store.save(source: original.record, name: "Reusable")
        let draft = try makeRefresh(of: first, in: library)
        try draft.recordCleanShutdown(bootID: UUID())
        _ = try store.saveRevision(source: draft.record, replacing: first)

        let clones = VMCloneStore(library: library)
        let cloneError = await #expect(throws: AgentVMError.self) {
            try await clones.createVM(from: first, options: .init(base: first))
        }
        #expect(cloneError?.message == "Select the current base revision and try again.")
        let tests = VMBaseTestStore(library: library)
        let testError = await #expect(throws: AgentVMError.self) {
            try await tests.run(first)
        }
        #expect(testError?.message == "Select the current base revision before starting a Test Run.")
        #expect(try tests.journal(first.id) == nil)
    }

    @MainActor @Test(arguments: [false, true])
    func rejectsKnownPre15TestRunsBeforeChangingTheLibrary(hasPreviousRun: Bool) async throws {
        let source = try makeSource(release: "14.6.1")
        let library = source.library
        defer { try? FileManager.default.removeItem(at: library.root) }
        try source.recordCleanShutdown(bootID: UUID())
        let base = try VMBaseStore(library: library).save(source: source.record, name: "Sonoma")
        let tests = VMBaseTestStore(library: library)
        let journal = library.root.appending(path: "base-tests/\(base.id.uuidString).json")
        if hasPreviousRun {
            let lease = try tests.lockOperation(base.id)
            defer { lease.release() }
            let passed = VMBaseTest(baseID: base.id, vmID: UUID(), bootID: UUID(), phase: .passed)
            try library.write(passed, to: journal)
        }
        let before = try? Data(contentsOf: journal)

        let error = await #expect(throws: AgentVMError.self) { try await tests.run(base) }
        #expect(error?.message == "Test Run requires macOS 15 or later. Its restore image is macOS 14.6.1.")
        #expect((try? Data(contentsOf: journal)) == before)
        #expect(try library.records() == [source.record])
    }

    @Test func refreshRecordsAnObservedSystemSeparatelyFromTheRestoreImage() throws {
        let source = try makeSource(release: "14.6.1")
        let library = source.library
        defer { try? FileManager.default.removeItem(at: library.root) }
        try source.recordCleanShutdown(bootID: UUID())
        let store = VMBaseStore(library: library)
        let base = try store.save(source: source.record, name: "Sonoma")
        let draft = try makeRefresh(of: base, in: library)
        #expect(try draft.startRefreshRun(bootID: UUID(), installers: nil) != nil)
        let observed = VMGuestSystem(release: "15.7.2", build: "24G325")
        let boot = UUID()
        try draft.recordCleanShutdown(bootID: boot, guestSystem: observed)
        #expect(draft.verifiedShutdownSystem(bootID: boot) == observed)
        #expect(draft.verifiedShutdownSystem(bootID: UUID()) == nil)
        let revision = try store.saveRevision(source: draft.record, replacing: base)
        #expect(revision.release == base.release && revision.build == base.build)
        #expect(revision.guestSystem == observed && revision.guestVersion?.major == 15)
        #expect(revision.testRunIneligibility == nil)
        let completed = try #require(try library.records().first { $0.id == draft.record.id })
        #expect(completed.refreshSourceRevisionID == nil && completed.supportsAgentVMGuest)
        #expect(completed.guestSystem == observed)

        var legacy = revision
        legacy.guestSystem = nil
        #expect(legacy.testRunIneligibility == nil)
        #expect(base.testRunIneligibility != nil)
    }

    @Test func initialBaseUsesAnOrdinaryVMsLastObservedUpgrade() throws {
        let source = try makeSource(release: "14.6.1")
        defer { try? FileManager.default.removeItem(at: source.library.root) }
        let system = VMGuestSystem(release: "15.7.2", build: "24G325")
        try source.recordCleanShutdown(bootID: UUID(), guestSystem: system)
        let previous = try #require(source.lastObservedShutdownSystem())
        try source.clearCleanShutdown()
        try source.recordCleanShutdown(bootID: UUID(), previousGuestSystem: previous)

        #expect(source.verifiedShutdownSystem() == nil)
        #expect(source.guestVersion?.major == 15)
        let base = try VMBaseStore(library: source.library).save(source: source.record, name: "Upgraded")
        #expect(base.release == "14.6.1" && base.guestSystem == system && base.testRunIneligibility == nil)
    }

    @Test func malformedSystemDoesNotInvalidateTheCleanShutdownReceipt() throws {
        try withSource { source in
            let boot = UUID()
            try source.recordCleanShutdown(bootID: boot)
            let receipt = source.directory.appending(path: "clean-shutdown.json")
            let data = try Data(contentsOf: receipt)
            var document = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            document["guestSystem"] = "malformed observation"
            try JSONSerialization.data(withJSONObject: document).write(to: receipt, options: .atomic)
            #expect(source.hasCleanShutdown(bootID: boot))
            #expect(source.verifiedShutdownSystem(bootID: boot) == nil)
        }
    }

    private func makeRefresh(of base: VMBaseRevision, in library: VMLibrary) throws -> VMRuntime {
        let record = VMRecord(
            id: UUID(), name: "Refresh", release: base.release, build: base.build, diskGiB: base.diskGiB,
            cpuCount: base.cpuCount, memoryGiB: base.memoryGiB, refreshSourceRevisionID: base.id)
        let runtime = VMRuntime(library: library, record: record)
        try FileManager.default.createDirectory(at: runtime.directory, withIntermediateDirectories: false)
        try library.write(record, to: runtime.directory.appending(path: "vm.json"))
        let source = VMBaseStore(library: library).directory(base.id)
        for name in ["disk.asif", "hardware", "auxiliary"] {
            try VMBaseStore.copyFile(
                at: source.appending(path: name), to: runtime.directory.appending(path: name), mode: 0o600)
        }
        try Data("refresh identity".utf8).write(to: runtime.directory.appending(path: "identity"))
        return runtime
    }

    private func withSource(_ body: (VMRuntime) throws -> Void) throws {
        let runtime = try makeSource()
        defer { try? FileManager.default.removeItem(at: runtime.library.root) }
        try body(runtime)
    }

    private func makeSource(release: String = "27.3") throws -> VMRuntime {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "avm-base-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let library = VMLibrary(root: root)
        try library.prepare()
        let vm = VMRecord(
            id: UUID(), name: "Source", release: release, build: "proof", diskGiB: 1, cpuCount: 4, memoryGiB: 8)
        let directory = library.instance(vm.id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try library.write(vm, to: directory.appending(path: "vm.json"))
        for name in ["identity", "hardware", "auxiliary"] {
            try Data(name.utf8).write(to: directory.appending(path: name))
        }
        let disk = directory.appending(path: "disk.asif")
        _ = try DiskImage(creating: .asif(url: disk, blockCount: 2 << 20, blockSize: .bytes512))
        return VMRuntime(library: library, record: vm)
    }
}
