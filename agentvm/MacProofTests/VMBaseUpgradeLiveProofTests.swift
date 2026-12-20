import Darwin
import Foundation
import Testing

@testable import AgentVM

@MainActor
struct VMBaseUpgradeLiveProofTests {
    private struct Original: Codable {
        let record: VMRecord
        let disk: VMFileIdentity
    }

    private let baseName = "AgentVM Proof — Base Upgrade"
    private let originalName = "AgentVM Proof — Upgrade Original"
    private let ownerMarker = "AgentVM Base Upgrade proof workspace"
    private var proofDirectory: URL {
        URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: ".build/base-upgrade-proof", directoryHint: .isDirectory)
    }

    private var proofLibrary: VMLibrary {
        .init(root: proofDirectory.appending(path: "Library", directoryHint: .isDirectory))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "automatic-guest"))
    func preparesUpgradeFromSavedDemo() async throws {
        let sourceLibrary = VMLibrary.configured(environment: [:])
        let seed = try #require(try sourceLibrary.records().first { $0.name == "AgentVM Demo — Setup Checklist" })
        try FileManager.default.createDirectory(
            at: proofDirectory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var prepared = false
        defer { if !prepared { try? FileManager.default.removeItem(at: proofDirectory) } }
        let library = proofLibrary
        try library.prepare()
        try library.write(ownerMarker, to: proofDirectory.appending(path: "owner.json"))
        let copy = try await copySeed(VMRuntime(library: sourceLibrary, record: seed), into: library)
        let base = try VMBaseStore(library: library).save(source: copy, name: baseName)
        try FileManager.default.removeItem(at: library.instance(copy.id))
        let host = try VMResourceBounds.host(minimum: base.resourceMinimum())
        let readOnly = try proofShare("Upgrade Proof Read Only", readOnly: true)
        let writable = try proofShare("Upgrade Proof Read Write", readOnly: false)
        var options = VMCloneOptions(base: base)
        options.name = originalName
        options.cpuCount = min(base.cpuCount + 1, host.cpuCount.upperBound)
        options.memoryGiB = min(base.memoryGiB + 1, host.memoryGiB.upperBound)
        options.sharedFolders = [readOnly, writable]
        let clones = VMCloneStore(library: library)
        _ = try await clones.createVM(from: base, options: options)
        _ = try await clones.createRefresh(from: base, networkOnStart: false)
        prepared = true
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "automatic-guest"))
    func preparesCodexMigrationFromSavedDemo() async throws {
        let sourceLibrary = VMLibrary.configured(environment: [:])
        let seed = try #require(try sourceLibrary.records().first { $0.name == "AgentVM Demo — Setup Checklist" })
        try FileManager.default.createDirectory(
            at: proofDirectory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var prepared = false
        defer { if !prepared { try? FileManager.default.removeItem(at: proofDirectory) } }
        let library = proofLibrary
        try library.prepare()
        try library.write(ownerMarker, to: proofDirectory.appending(path: "owner.json"))
        let copy = try await copySeed(VMRuntime(library: sourceLibrary, record: seed), into: library)
        let store = VMBaseStore(library: library)
        let base = try store.save(source: copy, name: baseName)
        _ = try store.save(source: copy, name: "AgentVM Proof — Codex Target Base")
        try FileManager.default.removeItem(at: library.instance(copy.id))
        var options = VMCloneOptions(base: base)
        options.name = originalName
        options.sharedFolders = [try prepareCodexFixture()]
        _ = try await VMCloneStore(library: library).createVM(from: base, options: options)
        prepared = true
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "automatic-guest"))
    func verifiesCodexResumeAfterReplacementReboot() throws {
        struct Witness: Decodable {
            let phase: String
            let boot: UUID
            let ok: Bool
            let signedIn: Bool
            let authenticatedTurn: Bool
            let error: String?
        }
        let library = try ownedProofLibrary()
        let records = try library.records()
        let original = try #require(records.first { $0.name == originalName })
        let replacement = try #require(records.first { $0.upgradeSourceVMID == original.id })
        let migration = VMCodexMigration(library: library, replacement: replacement)
        #expect(migration.phase(records: records, boots: [:]) == .complete)
        #expect(replacement.sharedFolders == original.sharedFolders)
        #expect(replacement.baseRevisionID != original.baseRevisionID)
        let share = proofDirectory.appending(path: "Codex Migration Proof")
        let witnesses = try ["seed", "before-reboot", "after-reboot", "original"].map { phase in
            let witness = try library.read(Witness.self, from: share.appending(path: "\(phase)-result.json"))
            try #require(witness.phase == phase && witness.ok, "\(witness.error ?? phase)")
            #expect(witness.signedIn)
            return witness
        }
        #expect(witnesses[1].boot != witnesses[2].boot)
        #expect(witnesses[2].authenticatedTurn)
        #expect(witnesses[0].boot != witnesses[2].boot)
        let data = library.instance(replacement.id).appending(path: "codex-migration/capture")
        #expect(!FileManager.default.fileExists(atPath: data.path))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "automatic-guest"))
    func recordsTheStoppedOriginalBeforeReplacement() throws {
        let library = try ownedProofLibrary()
        let original = try #require(try library.records().first { $0.name == originalName })
        let runtime = VMRuntime(library: library, record: original)
        try #require(!VMFileLock.isHeld(at: runtime.lock) && runtime.hasCleanShutdown())
        let disk = try VMFileIdentity(of: runtime.directory.appending(path: "disk.asif"))
        try library.write(Original(record: original, disk: disk), to: proofDirectory.appending(path: "original.json"))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "automatic-guest"))
    func verifiesReplacementAndOriginalStorageBeforeBoot() throws {
        let library = try ownedProofLibrary()
        let original = try library.read(Original.self, from: proofDirectory.appending(path: "original.json"))
        let records = try library.records()
        let unchanged = try #require(records.first { $0.id == original.record.id })
        #expect(unchanged == original.record)
        let sourceFolder = library.instance(unchanged.id)
        #expect(try VMFileIdentity(of: sourceFolder.appending(path: "disk.asif")) == original.disk)
        let replacement = try #require(records.first { $0.upgradeSourceVMID == unchanged.id })
        let options = VMCloneOptions(upgrading: unchanged)
        #expect(replacement.cpuCount == options.cpuCount && replacement.memoryGiB == options.memoryGiB)
        #expect(replacement.sharedFolders == options.sharedFolders)
        #expect(replacement.networkOnStart == options.networkOnStart)

        let store = VMBaseStore(library: library)
        let target = try #require(try store.currentRevisions().first { $0.name == baseName })
        #expect(target.number == 2 && replacement.baseRevisionID == target.id)
        #expect(unchanged.baseRevisionID == target.lineage?.predecessorID)
        let replacementDisk = library.instance(replacement.id).appending(path: "disk.asif")
        let baseDisk = store.directory(target.id).appending(path: "disk.asif")
        _ = try VMCloneStore.openStack(at: replacementDisk, baseDisk: baseDisk)
        #expect(try VMFileIdentity(of: replacementDisk) != original.disk)
        #expect(VMRuntime(library: library, record: replacement).status() == nil)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "automatic-guest"))
    func removesTheStoppedUpgradeProof() throws {
        let library = try ownedProofLibrary()
        try #require(VMLibrary.configured(environment: [:]).root != library.root)
        let bases = VMBaseStore(library: library)
        let revisions = try bases.revisions()
        let records = try library.records()
        let baseLeases = try revisions.map { try VMFileLock(at: bases.leaseURL($0.id)) }
        defer { for lease in baseLeases.reversed() { lease.release() } }
        let vmLeases = try records.flatMap { record in
            try VMRuntime(library: library, record: record).lockStoppedRecord(busy: "Shut down the proof VM first.")
        }
        defer { for lease in vmLeases.reversed() { lease.release() } }
        let publish = try VMFileLock(at: library.root.appending(path: "publish.lock"))
        defer { publish.release() }
        _ = try ownedProofLibrary()
        try #require(try library.records() == records && bases.revisions() == revisions)
        let retired = proofDirectory.deletingLastPathComponent().appending(path: ".retired-upgrade-proof-\(UUID())")
        try #require(renamex_np(proofDirectory.path, retired.path, UInt32(RENAME_EXCL)) == 0)
        try FileManager.default.removeItem(at: retired)
    }

    private func ownedProofLibrary() throws -> VMLibrary {
        let library = proofLibrary
        try library.requireOwnedDirectory(proofDirectory)
        try library.requireOwnedDirectory(library.root)
        let marker = try library.read(String.self, from: proofDirectory.appending(path: "owner.json"))
        try #require(marker == ownerMarker)
        return library
    }

    private func copySeed(_ source: VMRuntime, into library: VMLibrary) async throws -> VMRecord {
        let locks = try source.lockStoppedRecord(busy: "Shut down the saved demo before preparing the proof.")
        defer { for lock in locks.reversed() { lock.release() } }
        try #require(source.record.baseRevisionID == nil && source.hasCleanShutdown())
        let copy = VMRecord(
            id: UUID(), name: "Upgrade Proof Seed", release: source.record.release, build: source.record.build,
            diskGiB: source.record.diskGiB, cpuCount: source.record.cpuCount, memoryGiB: source.record.memoryGiB,
            minimumResources: source.record.minimumResources)
        let runtime = VMRuntime(library: library, record: copy)
        let original = source.directory
        let destination = runtime.directory
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        try await Task.detached {
            try VMCloneStore.copyDisk(from: original, to: destination, baseDisk: nil, capacity: copy.diskGiB)
            for file in ["hardware", "auxiliary", "identity", "mac-address"] {
                try VMBaseStore.copyFile(
                    at: original.appending(path: file), to: destination.appending(path: file), mode: 0o600)
            }
        }.value
        try #require(source.hasCleanShutdown())
        try library.write(copy, to: destination.appending(path: "vm.json"))
        // The scratch disk was copied with the original stopped and its clean receipt verified on both sides of the copy.
        try runtime.recordCleanShutdown(bootID: UUID())
        return copy
    }

    private func proofShare(_ name: String, readOnly: Bool) throws -> VMSharedFolder {
        let folder = proofDirectory.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data("Upgrade proof".utf8).write(to: folder.appending(path: "Host Marker.txt"))
        return try VMSharedFolder(directory: folder, name: name, readOnly: readOnly)
    }

    private func prepareCodexFixture() throws -> VMSharedFolder {
        let share = try proofShare("Codex Migration Proof", readOnly: false)
        let folder = try share.resolve()
        let script = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "CodexMigrationFixture.rb")
        try FileManager.default.copyItem(at: script, to: folder.appending(path: "CodexMigrationFixture.rb"))
        try FileManager.default.createDirectory(
            at: folder.appending(path: "Project"), withIntermediateDirectories: false)
        try Data().write(to: folder.appending(path: "agentvm-codex-proof"))
        for (name, phase) in [
            ("1 Prepare Codex Fixture", "seed"), ("2 Record Replacement Boot", "before-reboot"),
            ("3 Resume in Replacement", "after-reboot"), ("4 Resume in Original", "original"),
        ] {
            let file = folder.appending(path: "\(name).command")
            let launcher = """
                #!/bin/bash
                cd -- "$(dirname -- "$0")" || exit 1
                exec /usr/bin/ruby ./CodexMigrationFixture.rb \(phase)
                """
            try Data(launcher.utf8).write(to: file)
            try #require(chmod(file.path, 0o700) == 0)
        }
        return share
    }
}
