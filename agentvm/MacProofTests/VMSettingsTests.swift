import Foundation
import Testing
import Virtualization

@testable import AgentVM

@MainActor
struct VMSettingsTests {
    @Test func savesAStoppedVMAndKeepsItsExistingRecord() throws {
        try withLibrary { library in
            let original = try addVM(to: library)
            let runtime = VMRuntime(library: library, record: original)
            let folder = try makeFolder("Projects", in: library)
            #expect(original.sharedFolders == nil)

            let model = ManagerModel(library: library)
            try model.updateResources(original, cpuCount: 2, memoryGiB: 6)
            var updated = original
            updated.cpuCount = 2
            updated.memoryGiB = 6
            try model.updateSharedFolders(updated, folders: [folder], replacing: [])
            updated.sharedFolders = [folder]
            #expect(try library.records() == [updated])

            #expect(throws: AgentVMError.self) {
                try runtime.updateResources(cpuCount: 3, memoryGiB: 6)
            }
            let current = VMRuntime(library: library, record: updated)
            #expect(throws: AgentVMError.self) { try current.updateSharedFolders([], replacing: []) }
            try current.updateSharedFolders([], replacing: [folder])
            updated.sharedFolders = nil
            #expect(try library.records() == [updated])
            #expect(try folder.resolve().path == folder.path)
        }
    }

    @Test func preservesSettingsWhenRunningOrResourcesAreInvalid() throws {
        try withLibrary { library in
            let record = try addVM(to: library)
            let runtime = VMRuntime(library: library, record: record)
            #expect(throws: AgentVMError.self) {
                try runtime.updateResources(cpuCount: 1, memoryGiB: 0)
            }
            let lease = try VMFileLock(at: runtime.lock)
            defer { lease.release() }
            #expect(throws: AgentVMError.self) {
                try runtime.updateResources(cpuCount: 2, memoryGiB: 6)
            }
            #expect(throws: AgentVMError.self) { try runtime.updateSharedFolders([], replacing: []) }
            #expect(try library.records() == [record])
        }
    }

    @Test func rejectsDuplicateOrReservedGuestNamesAndReplacedFolders() throws {
        try withLibrary { library in
            let first = try makeFolder("Projects", in: library)
            var other = try makeFolder("Other", in: library)
            let invalid = [
                "projects", "AgentVM Setup", GuestSSHBootstrapRequest.shareName,
                GuestDeveloperToolsJob.shareName, "Bad/Name", "..", "",
            ]
            for name in invalid {
                other.name = name
                #expect(throws: AgentVMError.self) { try VMSharedFolder.resolveAll([first, other]) }
            }

            let path = URL(filePath: first.path, directoryHint: .isDirectory)
            let moved = path.deletingLastPathComponent().appending(path: "Moved Projects", directoryHint: .isDirectory)
            try FileManager.default.moveItem(at: path, to: moved)
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
            #expect(throws: AgentVMError.self) { try first.resolve() }
            try FileManager.default.removeItem(at: moved)
            #expect(throws: AgentVMError.self) { try first.resolve() }
        }
    }

    @Test func preservesLegacyShareNamesAndReservesOnlyActualWorkspaceMounts() throws {
        try withLibrary { library in
            var legacy = try makeFolder("AgentVM Project Notes", in: library)
            var project = try makeFolder("Widget", in: library)
            project.workspace = true
            try VMSharedFolder.validateNames([legacy, project])
            #expect(legacy.mountName == legacy.name)
            #expect(project.mountName != project.name)
            legacy.name = project.mountName.lowercased()
            #expect(throws: AgentVMError.self) { try VMSharedFolder.validateNames([legacy, project]) }
        }
    }

    @Test func refusesToEditUntilAutomaticSetupHasFinished() throws {
        try withLibrary { library in
            var record = try addVM(to: library)
            record.baseRevisionID = nil
            record.guestAccount = VMGuestAccount(
                fullName: "Proof Administrator", username: "proofadmin", installGuestAutomatically: true)
            let runtime = VMRuntime(library: library, record: record)
            try library.write(record, to: runtime.directory.appending(path: "vm.json"))
            #expect(try runtime.startRequirement() == .automaticPassword)
            let folder = try makeFolder("Projects", in: library)
            #expect(throws: AgentVMError.self) {
                try runtime.updateSharedFolders([folder], replacing: [])
            }
            #expect(throws: AgentVMError.self) { try runtime.updateResources(cpuCount: 2, memoryGiB: 6) }
            #expect(try library.records() == [record])
        }
    }

    @Test func changesHardwareEvenWhenASavedFolderIsUnavailable() throws {
        try withLibrary { library in
            let original = try addVM(to: library)
            let folder = try makeFolder("Projects", in: library)
            try VMRuntime(library: library, record: original).updateSharedFolders([folder], replacing: [])
            let configured = try #require(library.records().first)
            try FileManager.default.removeItem(at: URL(filePath: folder.path))
            #expect(throws: AgentVMError.self) { try folder.resolve() }
            try VMRuntime(library: library, record: configured).updateResources(cpuCount: 2, memoryGiB: 6)
            let edited = try #require(library.records().first)
            #expect(edited.cpuCount == 2 && edited.memoryGiB == 6)
            #expect(edited.sharedFolders == [folder])
        }
    }

    @Test func restoreDraftKeepsExplicitFoldersAcrossRetriesAndDecodesLegacyAttempts() throws {
        try withLibrary { library in
            let share = try makeFolder("Projects", in: library)
            let attempt = try library.begin(VMCreation(sharedFolders: [share]))
            #expect(try library.attempts().first?.options.sharedFolders == [share])
            let originalOptions = try JSONEncoder().encode(VMCreation())
            let legacy = try JSONDecoder().decode(VMCreation.self, from: originalOptions)
            #expect(legacy.sharedFolders == nil)
            #expect(legacy.networkOnStart != false)
            #expect(throws: AgentVMError.self) { try VMSharedFolder.validated([share], supported: false) }
            #expect(attempt.options.sharedFolders == [share])
        }
    }

    @Test func attachesUserFoldersWithTheirAccessOnlyOnOrdinaryBoots() throws {
        try withLibrary { library in
            var record = try addVM(to: library)
            let notes = try makeFolder("Notes", in: library)
            var projects = try makeFolder("Projects", in: library)
            projects.readOnly = false
            record.sharedFolders = [notes, projects]
            let runtime = VMRuntime(library: library, record: record)
            let ordinary = VZVirtualMachineConfiguration()
            try GuestSetupShare.attach(to: ordinary, sharedFolders: runtime.sharedFoldersAtStartup(privateSetup: false))
            let directories = try shares(in: ordinary)
            #expect(try #require(directories[notes.name]).isReadOnly)
            #expect(try #require(directories[projects.name]).isReadOnly == false)
            #expect(directories[notes.name]?.url.path == notes.path)
            #expect(Set(directories.keys) == [VMSharedFolder.setupName, notes.name, projects.name])

            let privateStartup = VZVirtualMachineConfiguration()
            try GuestSetupShare.attach(
                to: privateStartup, privateResult: library.root,
                sharedFolders: runtime.sharedFoldersAtStartup(privateSetup: true))
            let privateNames = Set(try shares(in: privateStartup).keys)
            #expect(privateNames == [VMSharedFolder.setupName, GuestSSHBootstrapRequest.shareName])
            record.temporaryTest = true
            #expect(VMRuntime(library: library, record: record).sharedFoldersAtStartup(privateSetup: false).isEmpty)
        }
    }

    private func shares(in configuration: VZVirtualMachineConfiguration) throws -> [String: VZSharedDirectory] {
        let device = try #require(configuration.directorySharingDevices.first as? VZVirtioFileSystemDeviceConfiguration)
        #expect(device.tag == VZVirtioFileSystemDeviceConfiguration.macOSGuestAutomountTag)
        return try #require(device.share as? VZMultipleDirectoryShare).directories
    }

    private func withLibrary(_ test: (VMLibrary) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let library = VMLibrary(root: root)
        defer { try? FileManager.default.removeItem(at: root) }
        try library.prepare()
        try test(library)
    }

    private func makeFolder(_ name: String, in library: VMLibrary) throws -> VMSharedFolder {
        let location = library.root.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: location, withIntermediateDirectories: false)
        return try VMSharedFolder(directory: location)
    }

    private func addVM(to library: VMLibrary) throws -> VMRecord {
        let record = VMRecord(
            id: UUID(), name: "Settings VM", release: "27.3", build: "proof", diskGiB: 160, cpuCount: 4, memoryGiB: 8,
            minimumResources: VMResourceMinimum(cpuCount: 2, memoryBytes: 4 << 30),
            baseRevisionID: UUID(), networkOnStart: false)
        let directory = library.instance(record.id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try library.write(record, to: directory.appending(path: "vm.json"))
        return record
    }
}
