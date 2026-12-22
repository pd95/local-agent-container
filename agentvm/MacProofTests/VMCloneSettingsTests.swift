import DiskImageKit
import Foundation
import Testing
import Virtualization

@testable import AgentVM

@MainActor
struct VMCloneSettingsTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "prepare"))
    func startupPreflightPreservesACleanDiskUntilBootIsAttempted() async throws {
        let library = VMLibrary(root: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: library.root) }
        try library.prepare()
        let record = try makeSource(in: library)
        let runtime = VMRuntime(library: library, record: record)
        let share = try #require(record.sharedFolders?.first)
        try FileManager.default.removeItem(at: URL(filePath: share.path))
        let runner = VMRunner(
            runtime: runtime, bootID: UUID(), showOnStart: false, connected: false, provisioning: nil,
            privateNetworkProof: nil)
        let preflight = await #expect(throws: AgentVMError.self) {
            _ = try await runner.startOnce { _, _ in Issue.record("Startup reached an unavailable share.") }
        }
        #expect(preflight?.message.contains("unavailable") == true)
        #expect(runtime.hasCleanShutdown())
        try runtime.updateSharedFolders([], replacing: [share])
        let saved = try #require(try library.records().first { $0.id == record.id })
        #expect(try VMBaseStore(library: library).save(source: saved, name: "After preflight").sourceVMID == saved.id)

        let edited = VMRuntime(library: library, record: saved)
        let next = VMRunner(
            runtime: edited, bootID: UUID(), showOnStart: false, connected: false, provisioning: nil,
            privateNetworkProof: nil)
        var attempted = false
        await #expect(throws: (any Error).self) {
            _ = try await next.startOnce { _, _ in
                attempted = true
                #expect(!edited.hasCleanShutdown())
                throw AgentVMError("Simulated interrupted startup.")
            }
        }
        #expect(attempted)
        #expect(!edited.hasCleanShutdown())
    }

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

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "prepare"))
    func clonedDescendantsInheritTheRefreshedGuestSystem() async throws {
        let library = VMLibrary(root: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: library.root) }
        try library.prepare()
        let source = try makeSource(in: library, release: "14.6.1")
        let bases = VMBaseStore(library: library)
        let clones = VMCloneStore(library: library)
        let base = try bases.save(source: source, name: "Sonoma")
        let refresh = try await clones.createRefresh(from: base, networkOnStart: false)
        let system = VMGuestSystem(release: "15.7.2", build: "24G325")
        try VMRuntime(library: library, record: refresh).recordCleanShutdown(bootID: UUID(), guestSystem: system)
        let revision = try bases.saveRevision(source: refresh, replacing: base)
        let silent = try await clones.createRefresh(from: revision, networkOnStart: false)
        let silentRuntime = VMRuntime(library: library, record: silent)
        try silentRuntime.recordCleanShutdown(bootID: UUID())
        #expect(silentRuntime.verifiedShutdownSystem() == nil)
        let latest = try bases.saveRevision(source: silent, replacing: revision)
        let completed = try #require(try library.records().first { $0.id == silent.id })
        #expect(completed.guestSystem == system && completed.supportsAgentVMGuest)
        #expect(latest.number == 3 && latest.release == "14.6.1" && latest.guestSystem == system)
        #expect(latest.testRunIneligibility == nil)

        var options = VMCloneOptions(base: latest)
        options.name = "From the refreshed base"
        let first = try await clones.createVM(from: latest, options: options)
        #expect(first.release == "14.6.1" && first.guestSystem == system && first.supportsAgentVMGuest)
        let firstRuntime = VMRuntime(library: library, record: first)
        try firstRuntime.recordCleanShutdown(bootID: UUID())
        options.name = "Descendant of the refreshed base"
        let descendant = try await clones.createVM(from: first, options: options)
        #expect(descendant.release == "14.6.1" && descendant.guestSystem == system && descendant.supportsAgentVMGuest)
    }

    private func makeSource(in library: VMLibrary, release: String? = nil) throws -> VMRecord {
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
                id: UUID(), name: "Clone Fixture", release: release ?? prepared.release, build: prepared.build,
                diskGiB: 1,
                cpuCount: prepared.cpuCount, memoryGiB: prepared.memoryGiB, minimumResources: prepared.minimumResources,
                sharedFolders: [sourceShare]),
            from: stage)
        // The test creates platform metadata and a blank disk, so no restore or guest boot is needed.
        try VMRuntime(library: library, record: source).recordCleanShutdown(bootID: UUID())
        return source
    }
}
