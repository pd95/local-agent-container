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
