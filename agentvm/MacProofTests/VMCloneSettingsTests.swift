import DiskImageKit
import Foundation
import Testing
import Virtualization

@testable import AgentVM

@MainActor
struct VMCloneSettingsTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "prepare"))
    func persistsExplicitFolderGrantsForBothCloneRoutes() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let library = VMLibrary(root: root)
        defer { try? FileManager.default.removeItem(at: root) }
        try library.prepare()
        let fixture = try makeSource(in: library)
        let base = try VMBaseStore(library: library).save(source: fixture, name: "Clone Settings Base")
        let store = VMCloneStore(library: library)

        var direct = VMCloneOptions(vm: fixture)
        #expect(direct.sharedFolders.isEmpty)
        #expect(!direct.networkOnStart)
        direct.name = "Default Direct Clone"
        let defaultClone = try await store.createVM(from: fixture, options: direct)
        #expect(defaultClone.sharedFolders == nil)

        let folder = library.root.appending(path: "Selected Projects", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let share = try VMSharedFolder(directory: folder, readOnly: false)
        direct.name = "Configured Direct Clone"
        direct.sharedFolders = [share]
        direct.networkOnStart = true
        let directClone = try await store.createVM(from: fixture, options: direct)
        #expect(directClone.sharedFolders == [share])
        #expect(directClone.connectsNetworkOnStart)

        var fromBase = VMCloneOptions(base: base)
        #expect(fromBase.sharedFolders.isEmpty)
        fromBase.name = "Configured Base Clone"
        fromBase.sharedFolders = [share]
        let baseClone = try await store.createVM(from: base, options: fromBase)
        #expect(baseClone.sharedFolders == [share] && baseClone.baseRevisionID == base.id)
        #expect(!baseClone.connectsNetworkOnStart)
        await #expect(throws: AgentVMError.self) {
            try await store.createVM(from: base, options: fromBase, testRunID: UUID())
        }
        let refresh = try await store.createRefresh(from: base, networkOnStart: false)
        #expect(refresh.sharedFolders == nil)
    }

    private func makeSource(in library: VMLibrary) throws -> VMRecord {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let checkpoint = try #require(try seed.reservation())
        let prepared = try #require(try seed.preparedVM(matching: checkpoint))
        let sourceFolder = seed.library.instance(prepared.id)
        let hardware = try Data(contentsOf: sourceFolder.appending(path: "hardware"))
        let platform = try #require(VZMacHardwareModel(dataRepresentation: hardware))
        try #require(platform.isSupported)

        let stage = library.root.appending(path: "stage", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
        try hardware.write(to: stage.appending(path: "hardware"))
        try VMHardware.newIdentity().write(to: stage)
        _ = try VZMacAuxiliaryStorage(
            creatingStorageAt: stage.appending(path: "auxiliary"), hardwareModel: platform, options: [])
        _ = try DiskImage(
            creating: .asif(url: stage.appending(path: "disk.asif"), blockCount: 1 << 21, blockSize: .bytes512))
        let folder = library.root.appending(path: "Source Only", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let sourceShare = try VMSharedFolder(directory: folder)
        let source = try library.publish(
            VMRecord(
                id: UUID(), name: "Clone Fixture", release: prepared.release, build: prepared.build, diskGiB: 1,
                cpuCount: prepared.cpuCount, memoryGiB: prepared.memoryGiB, minimumResources: prepared.minimumResources,
                sharedFolders: [sourceShare]),
            from: stage)
        // The test creates platform metadata and a blank disk, so no restore or guest boot is needed.
        try VMRuntime(library: library, record: source).recordCleanShutdown(bootID: UUID())
        return source
    }
}
