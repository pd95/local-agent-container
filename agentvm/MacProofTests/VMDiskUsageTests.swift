import AppKit
import Darwin
import DiskImageKit
import Foundation
import SwiftUI
import Testing

@testable import AgentVM

struct VMDiskUsageTests {
    @Test func measuresOverlayAndExactRevisionsWithoutCountingTheBaseForEachVM() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.library.root) }
        let files = await VMDiskUsage.measure(Set(fixture.disks.keys), in: fixture.library)
        for (target, disk) in fixture.disks {
            let expected = try #require(disk.resourceValues(forKeys: [.fileAllocatedSizeKey]).fileAllocatedSize)
            #expect(files[target]?.bytes == Int64(expected))
        }
        let expectedTotal = files.values.map(\.bytes).reduce(0, +)
        #expect(VMDiskUsage.summarize(Set(fixture.disks.keys), from: files).bytes == expectedTotal)
        try FileManager.default.removeItem(at: fixture.library.instance(fixture.clone.id))
        let remaining = await VMDiskUsage.measure(Set(fixture.disks.keys), in: fixture.library)
        let partial = VMDiskUsage.summarize(Set(fixture.disks.keys), from: remaining)
        #expect(partial.measured == 2 && partial.count == 3)
        #expect(partial.bytes == expectedTotal - (files[.vm(fixture.clone.id)]?.bytes ?? 0))
    }

    @Test func leavesMissingAndLinkedDisksUnavailableAndDeduplicatesHardLinks() async throws {
        let fixture = try makeFixture()
        let files = FileManager.default
        defer { try? files.removeItem(at: fixture.library.root) }
        let original = try #require(fixture.disks[.vm(fixture.clone.id)])
        let hardLink = try addDisk { try files.linkItem(at: original, to: $0) }
        let symbolicLink = try addDisk { try files.createSymbolicLink(at: $0, withDestinationURL: original) }
        let folderLinkID = UUID()
        try files.createSymbolicLink(
            at: fixture.library.instance(folderLinkID), withDestinationURL: original.deletingLastPathComponent())
        let missing = try addDisk { _ in }
        let targets: Set<VMDiskUsage.Target> = [
            .vm(fixture.clone.id), hardLink, symbolicLink, .vm(folderLinkID), missing,
        ]
        let measured = await VMDiskUsage.measure(targets, in: fixture.library)
        let summary = VMDiskUsage.summarize(targets, from: measured)
        #expect(measured.keys.count == 2 && measured[hardLink] != nil)
        #expect(summary.measured == 2 && summary.count == 5)
        #expect(summary.bytes == measured[.vm(fixture.clone.id)]?.bytes)
        #expect(VMDiskUsage.summarize([missing], from: measured).bytes == nil)

        func addDisk(_ create: (URL) throws -> Void) throws -> VMDiskUsage.Target {
            let id = UUID()
            let folder = fixture.library.instance(id)
            try files.createDirectory(at: folder, withIntermediateDirectories: false)
            try create(folder.appending(path: "disk.asif"))
            return .vm(id)
        }
    }

    @MainActor
    @Test func distinguishesAnEmptyCatalogFromAnUnreadableCatalog() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.library.root) }
        let model = ManagerModel(library: fixture.library)
        model.reload()
        #expect(model.vmCatalogReadable && model.baseCatalogReadable)
        let invalid = VMBaseStore(library: fixture.library).directory(UUID())
        try FileManager.default.createDirectory(at: invalid, withIntermediateDirectories: false)
        model.reload()
        #expect(model.vmCatalogReadable && !model.baseCatalogReadable)
        #expect(VMDiskUsage.summarize([], from: [:]).bytes == 0)
        #expect(VMDiskUsage.summarize([], from: [:], catalogComplete: false).bytes == nil)
    }

    @MainActor
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "keychain"))
    func opensDiskUsageInAnOwnedProofLibrary() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.library.root) }
        let cue = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: ".build/disk-usage-proof-state.json")
        defer { try? FileManager.default.removeItem(at: cue) }
        let model = ManagerModel(library: fixture.library)
        model.reload()
        model.selection = fixture.clone.id
        let window = NSWindow(contentViewController: NSHostingController(rootView: ManagerView(model: model)))
        window.title = "AgentVM Disk Usage Proof"
        window.setContentSize(NSSize(width: 840, height: 590))
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        defer { window.close() }
        try fixture.library.write(["pid": getpid()], to: cue)
        let deadline = ContinuousClock.now + .seconds(140)
        while window.isVisible, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(200))
        }
        try #require(!window.isVisible, "Close the Disk Usage proof window after verifying the screenshots.")
    }

    private struct Fixture {
        let library: VMLibrary
        let clone: VMRecord
        let disks: [VMDiskUsage.Target: URL]
    }

    private func makeFixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "avm-disk-usage-\(UUID().uuidString)", directoryHint: .isDirectory)
        let library = VMLibrary(root: root)
        let files = FileManager.default
        do {
            try library.prepare()
            let source = UUID()
            let first = VMBaseRevision(
                id: UUID(), name: "Disk Usage Base", sourceVMID: source, release: "27.3", build: "proof",
                diskGiB: 24, cpuCount: 4, memoryGiB: 8)
            let second = VMBaseRevision(
                id: UUID(), name: first.name, sourceVMID: source, release: first.release, build: first.build,
                diskGiB: first.diskGiB, cpuCount: first.cpuCount, memoryGiB: first.memoryGiB,
                lineage: .init(familyID: first.id, predecessorID: first.id, number: 2))
            let store = VMBaseStore(library: library)
            var disks: [VMDiskUsage.Target: URL] = [:]
            for base in [first, second] {
                let directory = store.directory(base.id)
                try files.createDirectory(at: directory, withIntermediateDirectories: false)
                try library.write(base, to: directory.appending(path: "base.json"))
                let disk = directory.appending(path: "disk.asif")
                _ = try DiskImage(creating: .asif(url: disk, blockCount: base.diskGiB << 21, blockSize: .bytes512))
                try files.setAttributes([.posixPermissions: 0o400], ofItemAtPath: disk.path)
                disks[.baseRevision(base.id)] = disk
            }
            let clone = VMRecord(
                id: UUID(), name: "Disk Usage Clone", release: first.release, build: first.build,
                diskGiB: first.diskGiB, cpuCount: first.cpuCount, memoryGiB: first.memoryGiB, baseRevisionID: first.id)
            let directory = library.instance(clone.id)
            try files.createDirectory(at: directory, withIntermediateDirectories: false)
            try library.write(clone, to: directory.appending(path: "vm.json"))
            let disk = directory.appending(path: "disk.asif")
            try VMCloneStore.createOverlay(
                at: disk, baseDisk: try #require(disks[.baseRevision(first.id)]), capacity: first.diskGiB)
            disks[.vm(clone.id)] = disk
            return Fixture(library: library, clone: clone, disks: disks)
        } catch {
            try? files.removeItem(at: root)
            throw error
        }
    }
}
