import Foundation
import Testing

@testable import AgentVM

struct VMLibraryRenameTests {
    @Test func renamesAStoppedVMWithoutChangingItsIdentity() throws {
        try withLibrary { library in
            let vm = try addVM("Build VM", in: library, base: UUID())
            let duplicate = try addVM("Existing VM", in: library)
            let runtime = VMRuntime(library: library, record: vm)

            #expect(throws: AgentVMError.self) { try runtime.rename("  ") }
            #expect(throws: AgentVMError.self) { try runtime.rename("existing vm") }
            #expect(throws: AgentVMError.self) { try runtime.rename(String(repeating: "a", count: 81)) }
            #expect(try library.records().contains(vm))

            try runtime.rename("  Build vm  ")
            var expected = vm
            expected.name = "Build vm"
            #expect(try library.records() == [expected, duplicate])
            #expect(throws: AgentVMError.self) { try runtime.rename("Stale VM") }
        }
    }

    @Test func refusesToRenameWhileTheRunnerOwnsTheVM() throws {
        try withLibrary { library in
            let vm = try addVM("Running VM", in: library)
            let runtime = VMRuntime(library: library, record: vm)
            let lease = try VMFileLock(at: runtime.lock)
            defer { lease.release() }

            #expect(throws: AgentVMError.self) { try runtime.rename("Renamed VM") }
            #expect(try library.records() == [vm])
        }
    }

    @Test func renamesTheBaseFamilyWithoutEditingRevisionsOrClonePins() throws {
        try withLibrary { library in
            let store = VMBaseStore(library: library)
            let first = try addBase("Build Base", to: store)
            let current = try addBase("Build Base", to: store, after: first)
            let other = try addBase("Existing Base", to: store)
            let clone = try addVM("Pinned Clone", in: library, base: first.id)

            #expect(try store.revision(first.id) == first)
            #expect(throws: AgentVMError.self) { try store.rename(first, to: "Historical") }
            #expect(throws: AgentVMError.self) { try store.rename(current, to: "existing base") }
            #expect(throws: AgentVMError.self) { try store.rename(current, to: "  ") }
            try store.rename(current, to: "build base")
            let renamed = try store.revision(current.id)
            #expect(renamed.name == "build base")
            try store.rename(renamed, to: "  Release Base  ")

            let catalog = try store.revisions()
            #expect(Set(catalog.filter { $0.name == "Release Base" }.map(\.id)) == [first.id, current.id])
            #expect(try store.currentRevisions().first { $0.name == "Release Base" }?.id == current.id)
            #expect(try store.revision(first.id).name == "Release Base")
            #expect(try store.revision(other.id) == other)
            #expect(try store.snapshot(first.id) == first)
            #expect(try store.snapshot(current.id) == current)
            #expect(try library.records() == [clone])
            #expect(try store.checkedName("Build Base") == "Build Base")
            #expect(throws: AgentVMError.self) { try store.checkedName("release base") }
        }
    }

    @Test func rejectsDamagedDisplayNameMetadataWithoutBlockingPinnedSnapshots() throws {
        try withLibrary { library in
            let store = VMBaseStore(library: library)
            let first = try addBase("Snapshot", to: store)
            try store.rename(first, to: "Display Name")
            let sidecar = library.basesDirectory.appending(path: ".name-\(first.familyID.uuidString).json")
            try library.write(42, to: sidecar)

            #expect(throws: AgentVMError.self) { try store.revision(first.id) }
            #expect(try store.snapshot(first.id) == first)

            try library.write(String(repeating: "a", count: 1025), to: sidecar)
            #expect(throws: AgentVMError.self) { try store.revisions() }
            #expect(try store.snapshot(first.id) == first)

            try FileManager.default.removeItem(at: sidecar)
            try FileManager.default.createSymbolicLink(at: sidecar, withDestinationURL: store.directory(first.id))
            #expect(throws: AgentVMError.self) { try store.revision(first.id) }
            #expect(try store.snapshot(first.id) == first)
        }
    }

    private func withLibrary(_ test: (VMLibrary) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let library = VMLibrary(root: root)
        defer { try? FileManager.default.removeItem(at: root) }
        try library.prepare()
        try test(library)
    }

    private func addVM(_ name: String, in library: VMLibrary, base: UUID? = nil) throws -> VMRecord {
        let vm = VMRecord(
            id: UUID(), name: name, release: "27.3", build: "proof", diskGiB: 160, cpuCount: 4, memoryGiB: 8,
            baseRevisionID: base, networkOnStart: false)
        let directory = library.instance(vm.id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try library.write(vm, to: directory.appending(path: "vm.json"))
        return vm
    }

    private func addBase(_ name: String, to store: VMBaseStore, after predecessor: VMBaseRevision? = nil) throws
        -> VMBaseRevision
    {
        let base = VMBaseRevision(
            id: UUID(), name: name, sourceVMID: UUID(), release: "27.3", build: "proof", diskGiB: 160,
            cpuCount: 4, memoryGiB: 8,
            lineage: predecessor.map { .init(familyID: $0.familyID, predecessorID: $0.id, number: $0.number + 1) })
        let directory = store.directory(base.id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try store.library.write(base, to: directory.appending(path: "base.json"))
        return base
    }
}
