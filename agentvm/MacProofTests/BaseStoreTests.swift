import DiskImageKit
import Foundation
import Testing

@testable import AgentVM

struct BaseStoreTests {
    @Test func savesAnIndependentReadOnlyBaseAndLeavesTheSource() throws {
        try withSource { runtime in
            let store = VMBaseStore(library: runtime.library)
            try runtime.recordCleanShutdown(bootID: UUID())
            let base = try store.save(source: runtime.record, name: "Reusable")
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
            #expect(throws: AgentVMError.self) { try store.save(source: refresh.record, name: "Bypass") }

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

    private func makeSource() throws -> VMRuntime {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "avm-base-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let library = VMLibrary(root: root)
        try library.prepare()
        let vm = VMRecord(
            id: UUID(), name: "Source", release: "27.3", build: "proof", diskGiB: 1, cpuCount: 4, memoryGiB: 8)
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
