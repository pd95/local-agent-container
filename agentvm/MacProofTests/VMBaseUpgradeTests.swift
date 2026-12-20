import Foundation
import Testing

@testable import AgentVM

struct VMBaseUpgradeTests {
    @Test func choosesCurrentRevisionsAndPrefersThePinnedFamily() throws {
        let first = revision(named: "Work")
        let second = revision(named: "Work", after: first)
        let current = revision(named: "Work", after: second)
        let other = revision(named: "Alternate")
        let versions = [first, second, current, other]
        let original = vm(pinnedTo: second)

        let upgrade = try #require(VMBaseUpgrade(source: original, revisions: versions))
        #expect(upgrade.original == second)
        #expect(upgrade.targets == [current, other])
        #expect(!VMBaseUpgrade.permits(first, insteadOf: second))
        let newer = try #require(VMBaseUpgrade(source: vm(pinnedTo: current), revisions: versions))
        #expect(newer.targets == [other])
    }

    @Test func includesExistingSharesAndLegacyStartupNetworkInReplacementDefaults() throws {
        var original = vm(pinnedTo: revision(named: "Work"))
        let shared = try VMSharedFolder(
            directory: FileManager.default.temporaryDirectory, name: "Workspace", readOnly: false)
        original.sharedFolders = [shared]
        let options = VMCloneOptions(upgrading: original)
        #expect(options.cpuCount == original.cpuCount && options.memoryGiB == original.memoryGiB)
        #expect(options.sharedFolders == [shared])
        #expect(options.networkOnStart)
        original.networkOnStart = false
        #expect(!VMCloneOptions(upgrading: original).networkOnStart)
    }

    @MainActor @Test func rejectsAStaleTargetAndAChangedOrRunningOriginalBeforeStaging() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let library = VMLibrary(root: root)
        defer { try? FileManager.default.removeItem(at: root) }
        try library.prepare()
        let first = revision(named: "Work")
        let prior = revision(named: "Work", after: first)
        let current = revision(named: "Work", after: prior)
        for base in [first, prior, current] {
            let directory = VMBaseStore(library: library).directory(base.id)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            try library.write(base, to: directory.appending(path: "base.json"))
        }
        let original = vm(pinnedTo: first)
        let runtime = VMRuntime(library: library, record: original)
        try FileManager.default.createDirectory(at: runtime.directory, withIntermediateDirectories: false)
        try library.write(original, to: runtime.directory.appending(path: "vm.json"))
        let store = VMCloneStore(library: library)
        var options = VMCloneOptions(upgrading: original)
        options.name = "Replacement"

        let stale = await #expect(throws: AgentVMError.self) {
            try await store.prepareUpgrade(from: original, to: prior, options: options)
        }
        #expect(stale?.message == "Select the current base revision and try again.")

        let lock = try VMFileLock(at: runtime.lock)
        let running = await #expect(throws: AgentVMError.self) {
            try await store.prepareUpgrade(from: original, to: current, options: options)
        }
        lock.release()
        #expect(running?.message == "Shut down this VM before preparing its replacement.")

        var changed = original
        changed.name = "Renamed original"
        try library.write(changed, to: runtime.directory.appending(path: "vm.json"))
        let outdated = await #expect(throws: AgentVMError.self) {
            try await store.prepareUpgrade(from: original, to: current, options: options)
        }
        #expect(outdated?.message == "This VM’s settings changed. Select it again to continue.")
        #expect(try library.records() == [changed])
    }

    private func vm(pinnedTo base: VMBaseRevision) -> VMRecord {
        .init(
            id: UUID(), name: "Original", release: base.release, build: base.build, diskGiB: base.diskGiB,
            cpuCount: 5, memoryGiB: 10, baseRevisionID: base.id)
    }

    private func revision(named name: String, after previous: VMBaseRevision? = nil) -> VMBaseRevision {
        .init(
            id: UUID(), name: name, sourceVMID: UUID(), release: "27.3", build: "26C62", diskGiB: 64,
            cpuCount: 4, memoryGiB: 8,
            lineage: previous.map { .init(familyID: $0.familyID, predecessorID: $0.id, number: $0.number + 1) })
    }
}
