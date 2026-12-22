import Darwin
import Foundation
import Testing

@testable import AgentVM

struct GuestAccountTests {
    @MainActor @Test func readsABoundedPasswordFromStandardInput() throws {
        let value = UUID().uuidString + " "
        let input = Pipe()
        try input.fileHandleForWriting.write(contentsOf: Data("\(value)\r\n".utf8))
        try input.fileHandleForWriting.close()
        #expect(try VMCommand.readGuestPassword(from: input.fileHandleForReading) == value)

        let oversized = Pipe()
        try oversized.fileHandleForWriting.write(
            contentsOf: Data(repeating: 0x61, count: VMGuestProvisioning.maximumPasswordBytes + 1))
        try oversized.fileHandleForWriting.close()
        #expect(throws: AgentVMError.self) {
            try VMCommand.readGuestPassword(from: oversized.fileHandleForReading)
        }
    }

    @MainActor @Test(arguments: [false, true])
    func setsRemoteLoginOnlyWhenRequested(_ remoteLogin: Bool) throws {
        let account = VMGuestAccount(fullName: "Proof User", username: "proofuser", remoteLogin: remoteLogin)
        let options = try account.startOptions(password: UUID().uuidString)
        let guest = try #require(options.guestProvisioningOptions)
        #expect(guest.username == account.username)
        #expect(guest.enablesRemoteLogin == remoteLogin)
        #expect(guest.logsInAutomatically == false)
    }

    @Test func requiresCredentialsUntilTheRecordedFirstStartup() throws {
        try withRuntime(account: VMGuestAccount(fullName: "Proof User", username: "proofuser")) { runtime in
            let initialPassword = VMGuestProvisioning(password: UUID().uuidString)
            #expect(try runtime.needsGuestAccount())
            #expect(throws: AgentVMError.self) { try runtime.checkGuestAccountInput(nil) }
            try runtime.checkGuestAccountInput(initialPassword)
            let boot = UUID()
            try runtime.recordFirstStartup(bootID: boot)
            #expect(try runtime.needsGuestAccount() == false)
            try runtime.checkGuestAccountInput(nil)
            #expect(throws: AgentVMError.self) { try runtime.checkGuestAccountInput(initialPassword) }
            let metadata = try Data(contentsOf: runtime.directory.appending(path: "vm.json"))
            #expect(metadata.range(of: Data(initialPassword.password.utf8)) == nil)
            let receipt = runtime.directory.appending(path: "first-startup.json")
            let startup = try runtime.library.read(VMFirstStartup.self, from: receipt)
            #expect(startup.bootID == boot)
            try Data("other VM".utf8).write(to: runtime.directory.appending(path: "identity"))
            #expect(throws: AgentVMError.self) { try runtime.needsGuestAccount() }
        }
    }

    @Test func keepsManualAndCloneRecordsOutOfProvisioning() throws {
        let initialPassword = VMGuestProvisioning(password: UUID().uuidString)
        try withRuntime(account: nil) { manual in
            #expect(try manual.needsGuestAccount() == false)
            try manual.checkGuestAccountInput(nil)
            #expect(throws: AgentVMError.self) { try manual.checkGuestAccountInput(initialPassword) }
        }
        let plan = VMGuestAccount(fullName: "Proof User", username: "proofuser")
        try withRuntime(account: plan, release: "26.6.2") { older in
            #expect(throws: AgentVMError.self) { try older.checkGuestAccountInput(initialPassword) }
        }
        try withRuntime(account: nil, baseRevisionID: UUID()) { clone in
            #expect(throws: AgentVMError.self) { try clone.checkGuestAccountInput(initialPassword) }
        }
    }

    @Test func allowsInstallersOnTheExplicitFirstAccountBoot() throws {
        let account = VMGuestAccount(fullName: "Proof User", username: "proofuser")
        try withRuntime(account: account) { runtime in
            #expect(throws: AgentVMError.self) {
                try runtime.checkInstallerStartup(automated: true, requirement: .normal)
            }
            try runtime.checkInstallerStartup(automated: true, requirement: .guestPassword)
            try runtime.recordFirstStartup(bootID: UUID())
            try runtime.checkInstallerStartup(automated: true, requirement: .normal)
            #expect(throws: AgentVMError.self) {
                try runtime.checkInstallerStartup(automated: true, requirement: .guestPassword)
            }
        }
    }

    @Test func rejectsANonregularFirstStartupRecordWithoutReadingIt() throws {
        try withRuntime(account: VMGuestAccount(fullName: "Proof User", username: "proofuser")) { runtime in
            let receipt = runtime.directory.appending(path: "first-startup.json")
            try #require(mkfifo(receipt.path, 0o600) == 0)
            #expect(throws: AgentVMError.self) { try runtime.needsGuestAccount() }
        }
    }

    private func withRuntime(
        account: VMGuestAccount?, release: String = "27.3", baseRevisionID: UUID? = nil,
        body: (VMRuntime) throws -> Void
    ) throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "avm-account-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = VMLibrary(root: root)
        try library.prepare()
        let stage = root.appending(path: "stage")
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
        try Data("proof identity".utf8).write(to: stage.appending(path: "identity"))
        let record = try library.publish(
            VMRecord(
                id: UUID(), name: "Guest Account Proof", release: release, build: "proof",
                diskGiB: 1, cpuCount: 4, memoryGiB: 8, baseRevisionID: baseRevisionID, guestAccount: account),
            from: stage)
        try body(VMRuntime(library: library, record: record))
    }
}
