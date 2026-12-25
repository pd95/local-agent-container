import Foundation
import Testing

@testable import AgentVM

@MainActor
struct VMLibraryLocationTests {
    @Test(.timeLimit(.minutes(1))) func listsVMsWithoutThePreferencesWarning() throws {
        try withFixture { folder, _ in
            let process = Process()
            let errors = Pipe()
            let executable = try #require(Bundle.main.executableURL)
            process.executableURL = executable
            process.arguments = ["--command", "list"]
            // Make the child's macOS diagnostics available on standard error under Xcode.
            process.environment = ["AGENTVM_STATE_DIR": folder.path, "OS_ACTIVITY_DT_MODE": "YES"]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = errors
            try process.run()
            let diagnostics = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            #expect(process.terminationStatus == 0, "\(diagnostics)")
            #expect(!diagnostics.contains("Using your own bundle identifier as an NSUserDefaults suite name"))
        }
    }

    @Test func sharesTheChosenPathAndKeepsTheEnvironmentOverride() throws {
        try withFixture { folder, preferences in
            let chosen = try VMLibrary.choose(folder, preferences: preferences)
            #expect(chosen.root.path == folder.path)
            #expect(try chosen.records().isEmpty)
            #expect(VMLibrary.configured(environment: [:], preferences: preferences).root.path == folder.path)
            let override = folder.appending(path: "override", directoryHint: .isDirectory)
            let configured = VMLibrary.configured(
                environment: ["AGENTVM_STATE_DIR": override.path], preferences: preferences)
            #expect(configured.root.path == override.path)
            try FileManager.default.removeItem(at: folder)
            let unavailable = VMLibrary.configured(environment: [:], preferences: preferences)
            #expect(unavailable.root.path == folder.path)
            #expect(throws: AgentVMError.self) { try unavailable.records() }
            #expect(throws: AgentVMError.self) { try unavailable.prepare() }
            #expect(!FileManager.default.fileExists(atPath: folder.path))
        }
    }

    @Test func leavesAnUnrecognizedFolderAndTheSavedChoiceAlone() throws {
        try withFixture { folder, preferences in
            _ = try VMLibrary.choose(folder, preferences: preferences)
            let other = folder.appending(path: "other")
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
            let file = other.appending(path: "unrelated.txt")
            try Data("fixture".utf8).write(to: file)
            #expect(throws: AgentVMError.self) { try VMLibrary.choose(other, preferences: preferences) }
            #expect(try FileManager.default.contentsOfDirectory(atPath: other.path) == ["unrelated.txt"])
            #expect(VMLibrary.configured(environment: [:], preferences: preferences).root.path == folder.path)
        }
    }

    @Test func browsesFromTheCurrentLibraryOrItsNearestExistingParent() throws {
        try withFixture { folder, _ in
            let current = VMLibrary(root: folder, mustExist: true)
            #expect(current.libraryPickerDirectory.path == folder.path)
            let unavailable = folder.appending(path: "missing/library", directoryHint: .isDirectory)
            let library = VMLibrary(root: unavailable, mustExist: true)
            #expect(library.libraryPickerDirectory.path == folder.path)
            #expect(!FileManager.default.fileExists(atPath: unavailable.path))
        }
    }

    @Test func inspectionIsReadOnlyAndConfirmingAReplacedFolderFails() throws {
        try withFixture { folder, preferences in
            _ = try VMLibrary.choose(folder, preferences: preferences)
            let selected = folder.appending(path: "Selected", directoryHint: .isDirectory)
            let original = folder.appending(path: "Original", directoryHint: .isDirectory)
            let files = FileManager.default
            try files.createDirectory(at: selected, withIntermediateDirectories: false)
            let preview = try VMLibrary.inspectSelection(selected)
            #expect(preview.kind == .empty)
            #expect(try files.contentsOfDirectory(atPath: selected.path).isEmpty)
            #expect(VMLibrary.configured(environment: [:], preferences: preferences).root.path == folder.path)

            try files.moveItem(at: selected, to: original)
            try files.createDirectory(at: selected, withIntermediateDirectories: false)
            #expect(throws: AgentVMError.self) { try VMLibrary.choose(preview, preferences: preferences) }
            #expect(try files.contentsOfDirectory(atPath: selected.path).isEmpty)
            #expect(try files.contentsOfDirectory(atPath: original.path).isEmpty)
            #expect(VMLibrary.configured(environment: [:], preferences: preferences).root.path == folder.path)

            let confirmed = try VMLibrary.choose(VMLibrary.inspectSelection(selected), preferences: preferences)
            #expect(confirmed.root.path == selected.path)
            #expect(try confirmed.records().isEmpty)
            #expect(try VMLibrary.inspectSelection(selected).kind == .existing)
        }
    }

    @Test func clearsASelectionAfterTheSelectedBundleDisappears() throws {
        try withFixture { folder, preferences in
            let library = try VMLibrary.choose(folder, preferences: preferences)
            let base = VMBaseRevision(
                id: UUID(), name: "Fixture", sourceVMID: UUID(), release: "27.3", build: "fixture",
                diskGiB: 1, cpuCount: 2, memoryGiB: 4)
            let directory = VMBaseStore(library: library).directory(base.id)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            try library.write(base, to: directory.appending(path: "base.json"))
            let model = ManagerModel(library: library)
            model.reload()
            #expect(model.selection == base.id)
            try FileManager.default.removeItem(at: directory)
            model.reload()
            #expect(model.bases.isEmpty)
            #expect(model.selection == nil)
        }
    }

    @Test func aBrokenBaseCatalogDoesNotFreezeVMUpdates() throws {
        try withFixture { folder, preferences in
            let library = try VMLibrary.choose(folder, preferences: preferences)
            let first = UUID()
            let next = UUID()
            try publishFixtureVM(first, in: library)
            let model = ManagerModel(library: library)
            model.reload()
            #expect(model.selection == first)

            let brokenBase = VMBaseStore(library: library).directory(UUID())
            try FileManager.default.createDirectory(at: brokenBase, withIntermediateDirectories: false)
            try publishFixtureVM(next, in: library)
            model.reload()
            #expect(Set(model.records.map(\.id)) == [first, next])
            #expect(model.selection == first)
            #expect(model.notice != nil)
        }
    }

    private func publishFixtureVM(_ id: UUID, in library: VMLibrary) throws {
        let stage = library.root.appending(path: "stage-\(id.uuidString)")
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
        _ = try library.publish(
            VMRecord(
                id: id, name: id.uuidString, release: "27.3", build: "fixture", diskGiB: 1, cpuCount: 2, memoryGiB: 4),
            from: stage)
    }

    private func withFixture(_ test: (URL, UserDefaults) throws -> Void) throws {
        let suite = "local.agentctl.AgentVM.location-test-\(UUID().uuidString)"
        let preferences = try #require(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appending(path: suite)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer {
            preferences.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        try test(folder, preferences)
    }
}
