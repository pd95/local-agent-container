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

    @Test func remembersOnlyConfirmedAdditionsToThisVM() throws {
        try withLibrary { library in
            let first = try addVM(to: library)
            let second = try addVM(to: library)
            var writable = try makeFolder("Writable", in: library)
            writable.readOnly = false
            let other = try makeFolder("Other", in: library)
            var draft = VMSharedFoldersOverview.Draft(
                original: [], folders: [writable, other], additions: [writable.id, other.id])
            #expect(draft.lastAdded == other)
            draft.folders.removeLast()
            #expect(draft.lastAdded == writable)
            draft.selected(other.id, replacing: writable.id)
            draft.folders = [other]
            #expect(draft.lastAdded == other)
            draft.selected(writable.id, replacing: other.id)
            draft.folders = [writable]
            let runtime = VMRuntime(library: library, record: first)
            try runtime.updateSharedFolders(draft.folders, replacing: [], rememberAccess: draft.lastAdded?.readOnly)
            let saved = try #require(try library.records().first { $0.id == first.id })
            #expect(!saved.newFolderReadOnly)
            #expect(try library.records().first { $0.id == second.id }?.newFolderReadOnly == true)
            let reopened = VMRuntime(library: library, record: saved)
            #expect(throws: AgentVMError.self) {
                try reopened.updateSharedFolders([writable, writable], replacing: [writable], rememberAccess: true)
            }
            try reopened.updateSharedFolders([writable, other], replacing: [writable])
            let changed = try #require(try library.records().first { $0.id == first.id })
            #expect(!changed.newFolderReadOnly)
            #expect(changed.sharedFolders == [writable, other])
            var replacement = VMSharedFoldersOverview.Draft(original: [writable], folders: [other])
            replacement.selected(other.id, replacing: writable.id)
            #expect(replacement.lastAdded == nil)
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

    @Test func mergesAProjectWithoutRebuildingExistingShares() throws {
        try withLibrary { library in
            let source = try makeFolder("Existing", in: library)
            let initial = VZSharedDirectory(url: try source.resolve(), readOnly: true)
            let setup = VZSharedDirectory(url: library.root, readOnly: true)
            let installers = VZSharedDirectory(url: library.root, readOnly: true)
            let current = VZMultipleDirectoryShare(directories: [
                VMSharedFolder.setupName: setup, source.mountName: initial,
                GuestDeveloperToolsJob.shareName: installers,
            ])
            var project = try makeFolder("Widget", in: library)
            project.workspace = true
            project.readOnly = false
            var boot = VMBoot(id: UUID(), networkConnected: false, activeShares: [source])
            let updated = try GuestSetupShare.changing(
                project, in: current, boot: boot, adding: true, mountName: project.mountName,
                setup: library.root, installers: library.root)
            #expect(updated.directories[source.name] === initial)
            #expect(updated.directories[VMSharedFolder.setupName] === setup)
            #expect(updated.directories[GuestDeveloperToolsJob.shareName] === installers)
            #expect(updated.directories[project.mountName]?.isReadOnly == false)
            #expect(GuestSetupShare.matches(updated, expected: updated))
            #expect(!GuestSetupShare.matches(current, expected: updated))
            #expect(throws: AgentVMError.self) {
                try GuestSetupShare.changing(
                    project, in: updated, boot: boot, adding: true, mountName: project.mountName,
                    setup: library.root, installers: library.root)
            }
            boot.activeShares = [source, project]
            let removed = try GuestSetupShare.changing(
                project, in: updated, boot: boot, adding: false, mountName: project.mountName,
                setup: library.root, installers: library.root)
            #expect(GuestSetupShare.matches(removed, expected: current))
            #expect(removed.directories[source.name] === initial)
            #expect(throws: AgentVMError.self) {
                try GuestSetupShare.changing(
                    project, in: updated, boot: boot, adding: false, mountName: source.name,
                    setup: library.root, installers: library.root)
            }
        }
    }

    @Test func shareOptionsDefaultToSavedReadOnlyAndRejectConflicts() throws {
        try withLibrary { library in
            let source = try makeFolder("Widget", in: library)
            let options = ["--folder", source.path]
            let defaults = try VMShareCommand.parseAdd(options)
            #expect(defaults.save && defaults.folder.readOnly && defaults.folder.project != nil)
            let live = try VMShareCommand.parseAdd(options + ["--read-write", "--this-boot", "--share-name", "Demo"])
            #expect(!live.save && !live.folder.readOnly && live.folder.name == "Demo")
            let invalid = [
                ["--read-write", "--read-write"], ["--share-name", "../Demo"], ["--folder"], ["--unknown"],
                ["--share-name", "AgentVM Codex Data"], ["--share-name", "AgentVM Codex Data 1"],
            ]
            for suffix in invalid {
                #expect(throws: AgentVMError.self) { try VMShareCommand.parseAdd(options + suffix) }
            }
            #expect(throws: AgentVMError.self) {
                try VMSharedFolder.validated([defaults.folder], supported: true, library: library)
            }
        }
    }

    @Test func confinesSavedByteChecksToRegularFilesInTheSelectedFolder() throws {
        try withLibrary { library in
            let folder = try makeFolder("Widget", in: library)
            let root = try folder.resolve()
            let file = root.appending(path: "File.swift")
            let bytes = Data([0, 1, 0, 255])
            try bytes.write(to: file)
            #expect(try VMShareVerification.read(folder, relative: "File.swift") == bytes)
            try FileManager.default.createSymbolicLink(at: root.appending(path: "Alias"), withDestinationURL: file)
            try FileManager.default.createSymbolicLink(at: root.appending(path: "Directory"), withDestinationURL: root)
            for path in ["../Other", "/file", "Alias", "Directory/File.swift", "a//b", "a/./b", "missing"] {
                #expect(throws: AgentVMError.self) { try VMShareVerification.read(folder, relative: path) }
            }
            let directory = root.appending(path: "Folder")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            #expect(throws: AgentVMError.self) { try VMShareVerification.read(folder, relative: "Folder") }
            let large = root.appending(path: "Large File")
            try Data().write(to: large)
            let handle = try FileHandle(forWritingTo: large)
            defer { try? handle.close() }
            try handle.truncate(atOffset: UInt64(VMShareVerification.limit + 1))
            #expect(throws: AgentVMError.self) { try VMShareVerification.read(folder, relative: "Large File") }
            let empty = Data()
            #expect(try VMShareVerification.matches(expected: empty, saved: empty, guest: empty))
            #expect(try !VMShareVerification.matches(expected: empty, saved: empty, guest: nil))
            #expect(throws: AgentVMError.self) {
                try VMShareVerification.matches(expected: bytes, saved: empty, guest: bytes)
            }
        }
    }

    @Test func acceptsFinderResultsOnlyForTheVerifiedNewProject() {
        let session = GuestShutdown.Session(guestBoot: UUID(), user: 501, app: UUID())
        let project = GuestWorkspace.Project(id: UUID(), name: "New", connection: UUID())
        var request = GuestWorkspace.Request(
            boot: UUID(), session: session, revision: UUID(), projects: [project], reveal: project.backing)
        func report(_ state: GuestWorkspace.State, opened: Bool = true) -> GuestWorkspace.Report {
            .init(
                boot: request.boot, session: session, revision: request.revision, root: "/Users/proof/workspace",
                states: [project.id: state], opened: opened)
        }
        #expect(request.valid)
        #expect(!report(.collision).matches(request))
        let ready = report(.ready)
        #expect(ready.matches(request))
        #expect(report(.ready, opened: false).matches(request))
        let stale = GuestWorkspace.Request(
            boot: request.boot, session: session, revision: UUID(), projects: [project], reveal: project.backing)
        #expect(!ready.matches(stale))
        request.reveal = UUID()
        #expect(!request.valid && !ready.matches(request))
        request.reveal = nil
        #expect(request.valid && !ready.matches(request))
    }

    @Test func rejectsStaleOrOverlappingLiveShares() throws {
        try withLibrary { library in
            let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            let child = home.appending(path: "Child")
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: home) }
            var folder = try VMSharedFolder(directory: child)
            folder.workspace = true
            let session = GuestShutdown.Session(guestBoot: UUID(), user: 501, app: UUID())
            let uptime = ProcessInfo.processInfo.systemUptime
            var boot = VMBoot(id: UUID(), networkConnected: false, shutdownSession: session, lastGuestContact: uptime)
            boot.guestBuild = .init(
                session: session, installed: .init(identity: Data(repeating: 1, count: 20)), supportsWorkspace: true)
            boot.guestBuildObservedAt = uptime
            boot.activeShares = []
            let revision = UUID()
            boot.workspace = .init(boot: boot.id, session: session, revision: revision, projects: [])
            let request = VMShareRequest(
                boot: boot.id, revision: revision, session: session, folder: folder, action: .add(save: false))
            try request.validate(against: boot, saved: [], in: library)
            let disconnect = VMShareRequest(
                boot: boot.id, revision: revision, session: session, folder: folder, action: .disconnect)
            boot.activeShares = [folder]
            try disconnect.validate(against: boot, saved: [], in: library)
            let remove = VMShareRequest(
                boot: boot.id, revision: revision, session: session, folder: folder, action: .remove)
            #expect(throws: AgentVMError.self) { try remove.validate(against: boot, saved: [], in: library) }
            try remove.validate(against: boot, saved: [folder], in: library)
            boot.activeShares = []
            let reconnect = VMShareRequest(
                boot: boot.id, revision: revision, session: session, folder: folder, action: .reconnect)
            try reconnect.validate(against: boot, saved: [folder], in: library)
            #expect(throws: AgentVMError.self) { try reconnect.validate(against: boot, saved: [], in: library) }
            boot.mountIDs = [folder.id: UUID()]
            #expect(boot.mountName(for: folder) != folder.mountName)
            #expect(throws: AgentVMError.self) { try request.validate(against: boot, saved: [], in: library) }
            boot.mountIDs = nil
            boot.activeShares = [try VMSharedFolder(directory: home, readOnly: false)]
            #expect(throws: AgentVMError.self) { try request.validate(against: boot, saved: [], in: library) }
            boot.activeShares = []
            boot.workspace = .init(boot: boot.id, session: session, revision: UUID(), projects: [])
            #expect(throws: AgentVMError.self) { try remove.validate(against: boot, saved: [folder], in: library) }
            #expect(throws: AgentVMError.self) { try request.validate(against: boot, saved: [], in: library) }
            boot.workspace = .init(boot: boot.id, session: session, revision: revision, projects: [])
            boot.shutdownSession = .init(guestBoot: session.guestBoot, user: session.user, app: UUID())
            #expect(throws: AgentVMError.self) { try request.validate(against: boot, saved: [], in: library) }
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
            #expect(throws: AgentVMError.self) {
                try VMSharedFolder.validated([share], supported: false, library: library)
            }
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
