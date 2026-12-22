import DiskImageKit
import Foundation
import Testing

@testable import AgentVM

struct VMCloneStoreTests {
    @Test func copiesStandaloneStorageIndependently() throws {
        try withDirectories { _, source, destination in
            let original = source.appending(path: "disk.asif")
            let copy = destination.appending(path: "disk.asif")
            _ = try DiskImage(creating: .asif(url: original, blockCount: 1 << 21, blockSize: .bytes512))
            let identity = try VMFileIdentity(of: original)

            try VMCloneStore.copyDisk(from: source, to: destination, baseDisk: nil, capacity: 1)
            #expect(try VMFileIdentity(of: copy).inode != identity.inode)
            let cloned = try DiskImage(opening: .open(url: copy))
            #expect(cloned.parentUUID == nil)
            try cloned.truncate(blockCount: 2 << 21)
            #expect(try VMFileIdentity(of: original) == identity)
            #expect(try DiskImage(opening: .open(url: original)).size == (1 << 30))
        }
    }

    @Test func opensIndependentSiblingOverlaysOnTheSameBase() throws {
        try withDirectories { root, source, destination in
            let base = root.appending(path: "base.asif")
            let original = source.appending(path: "disk.asif")
            let copy = destination.appending(path: "disk.asif")
            _ = try DiskImage(creating: .asif(url: base, blockCount: 1 << 21, blockSize: .bytes512))
            try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: base.path)
            try VMCloneStore.createOverlay(at: original, baseDisk: base, capacity: 1)
            let baseIdentity = try VMFileIdentity(of: base)
            let originalIdentity = try VMFileIdentity(of: original)

            try VMCloneStore.copyDisk(from: source, to: destination, baseDisk: base, capacity: 1)
            #expect(try VMFileIdentity(of: copy).inode != originalIdentity.inode)
            let sourceStack = try VMCloneStore.openStack(at: original, baseDisk: base)
            let copyStack = try VMCloneStore.openStack(at: copy, baseDisk: base)
            #expect(sourceStack.layers.count == 2 && copyStack.layers.count == 2)
            #expect(sourceStack.layers.last?.parentUUID == copyStack.layers.last?.parentUUID)
            #expect(copyStack.layers.last?.parentUUID == copyStack.layers.first?.layerUUID)
            #expect(try VMFileIdentity(of: original) == originalIdentity)
            #expect(try VMFileIdentity(of: base) == baseIdentity)
        }
    }

    @MainActor @Test func rejectsAnUncleanOrBusySourceWithoutPublishingAnotherVM() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let library = VMLibrary(root: root)
        defer { try? FileManager.default.removeItem(at: library.root) }
        try library.prepare()
        let record = VMRecord(
            id: UUID(), name: "Source", release: "27.3", build: "proof", diskGiB: 1, cpuCount: 4, memoryGiB: 8)
        let runtime = VMRuntime(library: library, record: record)
        try FileManager.default.createDirectory(at: runtime.directory, withIntermediateDirectories: false)
        try library.write(record, to: runtime.directory.appending(path: "vm.json"))
        let store = VMCloneStore(library: library)
        var options = VMCloneOptions(vm: record)
        options.name = "Clone"

        let noShutdown = await #expect(throws: AgentVMError.self) {
            try await store.createVM(from: record, options: options)
        }
        #expect(noShutdown?.message == "Shut down this VM normally before cloning it.")
        let running = try VMFileLock(at: runtime.lock)
        defer { running.release() }
        await #expect(throws: AgentVMError.self) { try await store.createVM(from: record, options: options) }
        #expect(try library.records() == [record])
    }

    private func withDirectories(_ test: (URL, URL, URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "source", directoryHint: .isDirectory)
        let destination = root.appending(path: "destination", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        try test(root, source, destination)
    }
}
