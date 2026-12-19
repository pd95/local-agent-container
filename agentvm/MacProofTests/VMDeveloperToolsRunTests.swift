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
            let installer = try #require(share.directories[GuestDeveloperToolsJob.shareName])
            #expect(installer.isReadOnly && installer.url == run.directory)
            try run.removeMedia(matching: identity)
            #expect(!FileManager.default.fileExists(atPath: run.directory.path))
            #expect(try Data(contentsOf: location) == contents)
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
