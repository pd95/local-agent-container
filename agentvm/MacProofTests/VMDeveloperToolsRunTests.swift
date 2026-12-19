import Foundation
import Testing
import Virtualization

@testable import AgentVM

@MainActor
struct VMDeveloperToolsRunTests {
    @Test func stagesOnlyTheExplicitInstallerAndAttachesItReadOnly() throws {
        try withRuntime { runtime in
            let location = runtime.library.root.appending(path: "Example CLT.dmg")
            let contents = Data("owned installer fixture".utf8)
            try contents.write(to: location)
            let jobID = UUID()
            let run = VMDeveloperToolsRun(runtime: runtime, id: jobID)
            let identity = try run.prepare([.commandLineTools: location])
            let job = try GuestDeveloperToolsJob.read(from: run.directory, id: jobID).job
            let media = try #require(job.media.first)
            #expect(job.media.count == 1 && media.tool == .commandLineTools && media.bytes == contents.count)
            #expect(try Data(contentsOf: run.directory.appending(path: media.fileName)) == contents)
            let files = try Set(FileManager.default.contentsOfDirectory(atPath: run.directory.path))
            #expect(files == [GuestDeveloperToolsJob.filename, media.fileName])
            #expect(throws: GuestDeveloperToolsError.self) {
                _ = try GuestDeveloperToolsJob.read(from: run.directory, id: UUID())
            }

            let configuration = VZVirtualMachineConfiguration()
            try GuestSetupShare.attach(to: configuration, developerTools: run.directory)
            let first = configuration.directorySharingDevices.first
            let device = try #require(first as? VZVirtioFileSystemDeviceConfiguration)
            let share = try #require(device.share as? VZMultipleDirectoryShare)
            let installer = try #require(share.directories["AgentVM Installers"])
            #expect(installer.isReadOnly && installer.url == run.directory)
            try run.removeMedia(matching: identity)
            #expect(!FileManager.default.fileExists(atPath: run.directory.path))
            #expect(try Data(contentsOf: location) == contents)
        }
    }

    @Test func sharesAdditionalFilesWithoutCreatingAnInstallJob() throws {
        try withRuntime { runtime in
            let source = runtime.library.root.appending(path: "Manual.pkg")
            let data = Data("manual file fixture".utf8)
            try data.write(to: source)
            let run = VMDeveloperToolsRun(runtime: runtime, id: UUID())
            let identity = try run.prepare([:], additionalFiles: [source])
            let manifest = try GuestDeveloperToolsJob.read(from: run.directory, id: run.id).job
            let additional = run.directory.appending(path: "Additional Files")
            #expect(manifest.media.isEmpty && manifest.hasAdditionalFiles == true)
            #expect(!FileManager.default.fileExists(atPath: run.statusFile.path))
            #expect(try FileManager.default.contentsOfDirectory(atPath: additional.path) == ["Manual.pkg"])
            #expect(try Data(contentsOf: additional.appending(path: "Manual.pkg")) == data)
            try run.removeMedia(matching: identity)
            #expect(!FileManager.default.fileExists(atPath: run.directory.path))
            #expect(try Data(contentsOf: source) == data)
        }
    }

    @Test func doesNotTreatAdditionalFilesAsAutomatedMedia() throws {
        try withRuntime { runtime in
            let automatic = runtime.library.root.appending(path: "CLT.dmg")
            let manual = runtime.library.root.appending(path: "commandLineTools.dmg")
            try Data("automatic fixture".utf8).write(to: automatic)
            try Data("manual fixture".utf8).write(to: manual)
            let run = VMDeveloperToolsRun(runtime: runtime, id: UUID())
            _ = try run.prepare([.commandLineTools: automatic], additionalFiles: [manual])
            let job = try GuestDeveloperToolsJob.read(from: run.directory, id: run.id).job
            #expect(job.media.map(\.tool) == [.commandLineTools] && job.hasAdditionalFiles == true)
            #expect(VMDeveloperToolsRun.readStatus(in: runtime)?.jobID == run.id)
            let staged = try #require(job.media.first)
            let source = try GuestInstallerFile(staged, in: run.directory)
            #expect(try Data(contentsOf: source.checkedURL()) == Data("automatic fixture".utf8))
        }
    }

    @Test func preservesInstallerChoicesInRestoreOptionsAndChecksGuestSupport() throws {
        try withRuntime { runtime in
            let extra = runtime.library.root.appending(path: "extra.txt")
            let media = runtime.library.root.appending(path: "Xcode.xip")
            try Data().write(to: extra)
            try Data("Xcode fixture".utf8).write(to: media)
            let selection = VMInstallerSelection(tools: [.xcode: media], additionalFiles: [extra])
            var options = VMCreation()
            let legacy = try JSONEncoder().encode(options)
            #expect(try JSONDecoder().decode(VMCreation.self, from: legacy).installers == nil)
            options.installers = selection
            let saved = try JSONEncoder().encode(options)
            #expect(try JSONDecoder().decode(VMCreation.self, from: saved).installers == selection)
            try selection.validate(guestMajor: 15, sharedFolders: [])
            #expect(throws: AgentVMError.self) { try selection.validate(guestMajor: 14, sharedFolders: []) }
            let filesOnly = VMInstallerSelection(tools: [:], additionalFiles: [extra])
            try filesOnly.validate(guestMajor: 13, sharedFolders: [])
            #expect(throws: AgentVMError.self) { try filesOnly.validate(guestMajor: 12, sharedFolders: []) }
        }
    }

    @Test func rejectsAReplacedInstallerPathAfterDigestVerification() throws {
        try withRuntime { runtime in
            let original = runtime.library.root.appending(path: "CLT.dmg")
            let bytes = Data("original installer".utf8)
            try bytes.write(to: original)
            let run = VMDeveloperToolsRun(runtime: runtime, id: UUID())
            _ = try run.prepare([.commandLineTools: original])
            let job = try GuestDeveloperToolsJob.read(from: run.directory, id: run.id).job
            let media = try #require(job.media.first)
            let verified = try GuestInstallerFile(media, in: run.directory)
            let staged = try verified.checkedURL()
            try bytes.write(to: staged, options: .atomic)
            #expect(throws: GuestDeveloperToolsError.self) { try verified.checkedURL() }
        }
    }

    @Test func rejectsAdditionalFileAliasesAndConflictingNames() throws {
        try withRuntime { runtime in
            let first = runtime.library.root.appending(path: "notes.txt")
            let secondFolder = runtime.directory
            let second = secondFolder.appending(path: "Notes.txt")
            let alias = runtime.library.root.appending(path: "alias.txt")
            try Data().write(to: first)
            try Data().write(to: second)
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: first)
            let run = VMDeveloperToolsRun(runtime: runtime, id: UUID())
            #expect(throws: AgentVMError.self) { try run.prepare([:], additionalFiles: [first, second]) }
            #expect(throws: AgentVMError.self) { try run.prepare([:], additionalFiles: [alias]) }
            #expect(throws: AgentVMError.self) { try run.prepare([:], additionalFiles: [secondFolder]) }
            #expect(!FileManager.default.fileExists(atPath: run.directory.path))
        }
    }

    @Test func preservesAnExistingInstallersShareOnAnOrdinaryBoot() throws {
        try withRuntime { runtime in
            let userShare = try VMSharedFolder(directory: runtime.library.root, name: "agentvm installers")
            let configuration = VZVirtualMachineConfiguration()
            try GuestSetupShare.attach(to: configuration, sharedFolders: [userShare])
            let first = configuration.directorySharingDevices.first
            let device = try #require(first as? VZVirtioFileSystemDeviceConfiguration)
            let share = try #require(device.share as? VZMultipleDirectoryShare)
            #expect(share.directories[userShare.name]?.url.path == userShare.path)
            #expect(throws: AgentVMError.self) {
                try GuestSetupShare.attach(
                    to: configuration, sharedFolders: [userShare], developerTools: runtime.directory)
            }
        }
    }

    @Test func rejectsWrongInstallerFormatsAndCleansPartialStaging() throws {
        try withRuntime { runtime in
            let package = runtime.library.root.appending(path: "Example.pkg")
            try Data("fixture".utf8).write(to: package)
            let run = VMDeveloperToolsRun(runtime: runtime, id: UUID())
            #expect(throws: GuestDeveloperToolsError.self) { try run.prepare([.xcode: package]) }
            #expect(!FileManager.default.fileExists(atPath: run.directory.path))
            #expect(FileManager.default.fileExists(atPath: package.path))
        }
    }

    @Test func rejectsAnUntrustedPackageEvenWithTheAppleIssuerName() {
        let trusted = """
            Package "Command Line Tools.pkg":
               Status: signed Apple Software
               Certificate Chain:
                1. Software Update
                2. Apple Software Update Certification Authority
                   SHA256 Fingerprint:
                     12 99 E9 BF E7 76 A2 9F F4 52 F8 C4 F5 E5 5F 3B
                     4D FD 29 34 34 9D D1 85 0B 82 74 F3 5C 71 74 5C
                   ------------------------------------------------------------
                3. Apple Root CA
            """
        #expect(GuestApplePackageTrust.isSoftwareUpdateSignature(trusted))
        let status = "signed Apple Software"
        let untrusted = trusted.replacingOccurrences(of: status, with: "not trusted")
        let differentIssuer = trusted.replacingOccurrences(of: "12 99 E9", with: "00 99 E9")
        #expect(!GuestApplePackageTrust.isSoftwareUpdateSignature(untrusted))
        #expect(!GuestApplePackageTrust.isSoftwareUpdateSignature(differentIssuer))
    }

    @Test func anOrdinaryRestartDoesNotResumeAnInterruptedInstallStatus() throws {
        try withRuntime { runtime in
            let previous = UUID()
            try VMDeveloperToolsRun(runtime: runtime, id: previous).write(.init(jobID: previous, phase: .installing))
            let ordinary = UUID()
            let session = runtime.session(ordinary)
            try FileManager.default.createDirectory(at: session, withIntermediateDirectories: false)
            let runner = try VMFileLock(at: runtime.lock)
            let sessionLock = try VMFileLock(at: session.appending(path: "session.lock"))
            defer {
                sessionLock.release()
                runner.release()
            }
            try runtime.library.write(VMBoot(id: ordinary, networkConnected: false), to: runtime.statusFile)
            #expect(runtime.status()?.id == ordinary)
            #expect(VMDeveloperToolsRun.readStatus(in: runtime)?.phase == .interrupted)
        }
    }

    @Test func refusesToRemoveAReplacementMediaDirectory() throws {
        try withRuntime { runtime in
            let image = runtime.library.root.appending(path: "Example.dmg")
            try Data("fixture".utf8).write(to: image)
            let run = VMDeveloperToolsRun(runtime: runtime, id: UUID())
            let identity = try run.prepare([.commandLineTools: image])
            let moved = runtime.directory.appending(path: "moved-media")
            try FileManager.default.moveItem(at: run.directory, to: moved)
            try FileManager.default.createDirectory(
                at: run.directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            #expect(throws: AgentVMError.self) { try run.removeMedia(matching: identity) }
            #expect(FileManager.default.fileExists(atPath: run.directory.path))
        }
    }

    private func withRuntime(_ test: (VMRuntime) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let library = VMLibrary(root: root)
        defer { try? FileManager.default.removeItem(at: root) }
        try library.prepare()
        let record = VMRecord(
            id: UUID(), name: "Developer Tools Fixture", release: "27.3", build: "proof",
            diskGiB: 4, cpuCount: 4, memoryGiB: 8)
        let runtime = VMRuntime(library: library, record: record)
        try FileManager.default.createDirectory(at: runtime.directory, withIntermediateDirectories: false)
        try test(runtime)
    }
}
