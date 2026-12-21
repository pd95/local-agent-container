import Foundation
import Testing

@testable import AgentVM

@MainActor
struct VMLibraryTrashTests {
    @Test(arguments: ["private-setup.lock", "launch.lock", "runner.lock"])
    func refusesToTrashABusyVMWithoutABootStatus(lock: String) throws {
        try withFixture { library, trash, base, source in
            let runtime = VMRuntime(library: library, record: source)
            let held = try VMFileLock(at: runtime.directory.appending(path: lock))
            defer { held.release() }
            #expect(throws: AgentVMError.self) { try move(.vm(source), with: trash) }
            #expect(try library.records() == [source])
            #expect(try VMBaseStore(library: library).revision(base.id) == base)
        }
    }

    @Test func protectsPinnedBasesButAllowsTheirOriginalVMToBeTrashed() throws {
        try withFixture { library, trash, base, source in
            let clone = try publishVM("Dependent clone", base: base.id, in: library)
            #expect(throws: AgentVMError.self) { try move(.base(base), with: trash) }
            try move(.vm(source), with: trash)
            #expect(try library.records() == [clone])
            #expect(try VMBaseStore(library: library).revision(base.id) == base)
            try move(.vm(clone), with: trash)
            try move(.base(base), with: trash)
            #expect(try library.records().isEmpty)
            #expect(try VMBaseStore(library: library).revisions().isEmpty)
        }
    }

    @Test func protectsABaseWithACloneLeaseOrUnfinishedTest() throws {
        try withFixture { library, trash, base, _ in
            let store = VMBaseStore(library: library)
            let lease = try VMFileLock(at: store.leaseURL(base.id))
            #expect(throws: AgentVMError.self) { try move(.base(base), with: trash) }
            lease.release()
            let tests = VMBaseTestStore(library: library)
            let operation = try tests.lockOperation(base.id)
            #expect(throws: AgentVMError.self) { try move(.base(base), with: trash) }
            operation.release()
            let journal = library.root.appending(path: "base-tests/\(base.id.uuidString).json")
            var test = VMBaseTest(baseID: base.id, vmID: UUID(), bootID: UUID(), phase: .needsGuest)
            try library.write(test, to: journal)
            #expect(throws: AgentVMError.self) { try move(.base(base), with: trash) }
            test.phase = .passed
            try library.write(test, to: journal)
            try move(.base(base), with: trash)
            #expect(try store.revisions().isEmpty)
        }
    }

    @Test func currentBaseMovesEveryRevisionButHistoricalSelectionMovesOnlyOne() throws {
        try withFixture { library, trash, base, _ in
            let second = try publishRevision(after: base, in: library)
            let current = try publishRevision(after: second, in: library)
            let store = VMBaseStore(library: library)
            let old = try trash.candidate(for: .base(second, scope: .revision))
            #expect(old.revisionCount == 1)
            try trash.move(old)
            #expect(Set(try store.revisions().map(\.id)) == [base.id, current.id])

            let family = try trash.candidate(for: .base(current))
            #expect(family.ids == [base.id, current.id])
            try trash.move(family)
            #expect(try store.revisions().isEmpty)
            for id in [base.id, second.id, current.id] {
                #expect(FileManager.default.fileExists(atPath: trashedPath(id, in: library).path))
            }
        }
    }

    @Test func aPinnedOlderRevisionBlocksTheWholeFamilyBeforeAnyMove() throws {
        try withFixture { library, trash, base, _ in
            let current = try publishRevision(after: base, in: library)
            let clone = try publishVM("Older revision clone", base: base.id, in: library)
            #expect(throws: AgentVMError.self) { try move(.base(current), with: trash) }
            #expect(Set(try VMBaseStore(library: library).revisions().map(\.id)) == [base.id, current.id])
            #expect(!FileManager.default.fileExists(atPath: trashedPath(current.id, in: library).path))
            try move(.vm(clone), with: trash)
            let lease = try VMFileLock(at: VMBaseStore(library: library).leaseURL(base.id))
            defer { lease.release() }
            #expect(throws: AgentVMError.self) { try move(.base(current), with: trash) }
            #expect(Set(try VMBaseStore(library: library).revisions().map(\.id)) == [base.id, current.id])
        }
    }

    @Test func rejectsTheConfirmedFamilyWhenANewerRevisionAppears() throws {
        try withFixture { library, trash, base, _ in
            let second = try publishRevision(after: base, in: library)
            let confirmed = try trash.candidate(for: .base(second))
            let current = try publishRevision(after: second, in: library)
            #expect(throws: AgentVMError.self) { try trash.move(confirmed) }
            #expect(Set(try VMBaseStore(library: library).revisions().map(\.id)) == [base.id, second.id, current.id])
            #expect(!FileManager.default.fileExists(atPath: trashedPath(base.id, in: library).path))
        }
    }

    @Test func aTrashErrorReportsPriorMovesAndLeavesTheCurrentRevisionAvailableForRetry() throws {
        try withFixture { library, trash, base, _ in
            let current = try publishRevision(after: base, in: library)
            let interrupted = VMLibraryTrash(library: library) { url in
                if url.lastPathComponent == current.id.uuidString { throw AgentVMError("Trash unavailable") }
                try trash.moveToTrash(url)
            }
            let confirmed = try interrupted.candidate(for: .base(current))
            let error = #expect(throws: AgentVMError.self) { try interrupted.move(confirmed) }
            #expect(error?.localizedDescription.contains("Moved 1 of 2 revisions") == true)
            #expect(error?.localizedDescription.contains("Still in the library: Revision 2") == true)
            #expect(try VMBaseStore(library: library).currentRevisions() == [current])
            #expect(FileManager.default.fileExists(atPath: trashedPath(base.id, in: library).path))
            try move(.base(current), with: trash)
            #expect(try VMBaseStore(library: library).revisions().isEmpty)
        }
    }

    @Test func protectsARevisionThatStillProvesARefreshWasPublished() throws {
        try withFixture { library, trash, base, _ in
            var refresh = try publishVM("Finished refresh", base: nil, in: library)
            refresh.refreshSourceRevisionID = base.id
            try library.write(refresh, to: library.instance(refresh.id).appending(path: "vm.json"))
            let second = try publishRevision(after: base, source: refresh.id, in: library)
            let current = try publishRevision(after: second, in: library)
            #expect(throws: AgentVMError.self) { try move(.base(second, scope: .revision), with: trash) }
            #expect(throws: AgentVMError.self) { try move(.base(current), with: trash) }
            #expect(Set(try VMBaseStore(library: library).revisions().map(\.id)) == [base.id, second.id, current.id])
        }
    }

    @Test func aTrashFailureLeavesTheItemInTheLibrary() throws {
        try withFixture { library, _, _, source in
            let unavailable = VMLibraryTrash(library: library) { _ in throw AgentVMError("Trash unavailable") }
            #expect(throws: AgentVMError.self) { try move(.vm(source), with: unavailable) }
            let remaining = try library.records()
            #expect(remaining == [source])
        }
    }

    @Test func requestsAFullRecaptureAndKeepsHostCodexPayloadOutOfTrash() throws {
        try withFixture { library, trash, base, source in
            var replacement = try publishVM("Replacement", base: base.id, in: library)
            replacement.copyCodexOnUpgrade = true
            replacement.upgradeSourceVMID = source.id
            let vm = library.instance(replacement.id)
            try library.write(replacement, to: vm.appending(path: "vm.json"))
            let transfer = vm.appending(path: "codex-migration")
            let payload = transfer.appending(path: "capture/payload")
            try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
            try Data("synthetic sign-in".utf8).write(to: payload.appending(path: "file-0"))
            let legacy = #"{"captured":true,"imported":false,"skipped":false,"outcome":"complete"}"#
            try Data(legacy.utf8).write(to: transfer.appending(path: "status.json"))
            let migration = VMCodexMigration(library: library, replacement: replacement)
            let phase = migration.phase(records: [replacement, source], boots: [:])
            #expect(phase == .pending(.export, .oldCapture))

            try move(.vm(replacement), with: trash)
            let discarded = library.root.appending(path: "fixture-trash/\(replacement.id.uuidString)")
            #expect(FileManager.default.fileExists(atPath: discarded.path))
            #expect(!FileManager.default.fileExists(atPath: discarded.appending(path: "codex-migration/capture").path))
            #expect(try library.records() == [source])
        }
    }

    @Test(arguments: [false, true])
    func refusesAReplacementWithIdenticalMetadata(isBase: Bool) throws {
        try withFixture { library, trash, base, source in
            let item: VMLibraryTrash.Item = isBase ? .base(base) : .vm(source)
            let candidate = try trash.candidate(for: item)
            let directory = isBase ? VMBaseStore(library: library).directory(base.id) : library.instance(source.id)
            let original = library.root.appending(path: "moved-original")
            let files = FileManager.default
            try files.moveItem(at: directory, to: original)
            try files.copyItem(at: original, to: directory)
            #expect(throws: AgentVMError.self) { try trash.move(candidate) }
            #expect(files.fileExists(atPath: directory.path))
            #expect(files.fileExists(atPath: original.path))
            let trashedItems = try files.contentsOfDirectory(atPath: library.root.appending(path: "fixture-trash").path)
            #expect(trashedItems.isEmpty)
        }
    }

    private func move(_ item: VMLibraryTrash.Item, with trash: VMLibraryTrash) throws {
        try trash.move(trash.candidate(for: item))
    }

    private func trashedPath(_ id: UUID, in library: VMLibrary) -> URL {
        library.root.appending(path: "fixture-trash/\(id.uuidString)")
    }

    private func publishRevision(after base: VMBaseRevision, source: UUID = UUID(), in library: VMLibrary) throws
        -> VMBaseRevision
    {
        let revision = VMBaseRevision(
            id: UUID(), name: base.name, sourceVMID: source, release: base.release, build: base.build,
            diskGiB: base.diskGiB, cpuCount: base.cpuCount, memoryGiB: base.memoryGiB,
            lineage: .init(familyID: base.familyID, predecessorID: base.id, number: base.number + 1))
        let directory = VMBaseStore(library: library).directory(revision.id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try library.write(revision, to: directory.appending(path: "base.json"))
        return revision
    }

    private func withFixture(
        _ test: (VMLibrary, VMLibraryTrash, VMBaseRevision, VMRecord) throws -> Void
    ) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "avm-trash-\(UUID().uuidString)")
        let library = VMLibrary(root: folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        try library.prepare()
        let holding = folder.appending(path: "fixture-trash")
        try FileManager.default.createDirectory(at: holding, withIntermediateDirectories: false)
        let trash = VMLibraryTrash(library: library) { url in
            try FileManager.default.moveItem(at: url, to: holding.appending(path: url.lastPathComponent))
        }
        let source = try publishVM("Source", base: nil, in: library)
        let base = VMBaseRevision(
            id: UUID(), name: "Saved base", sourceVMID: source.id, release: "27.3", build: "fixture",
            diskGiB: 1, cpuCount: 2, memoryGiB: 4)
        let directory = VMBaseStore(library: library).directory(base.id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try library.write(base, to: directory.appending(path: "base.json"))
        try test(library, trash, base, source)
    }

    private func publishVM(_ name: String, base: UUID?, in library: VMLibrary) throws -> VMRecord {
        let id = UUID()
        let stage = library.root.appending(path: "stage-\(id.uuidString)")
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
        return try library.publish(
            VMRecord(
                id: id, name: name, release: "27.3", build: "fixture", diskGiB: 1, cpuCount: 2, memoryGiB: 4,
                baseRevisionID: base),
            from: stage)
    }
}
