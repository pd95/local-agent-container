import Foundation
import Testing

@testable import AgentVM

@MainActor
struct VMGuestPasswordCopyProofTests {
    private struct Copy: Codable {
        let id: UUID
        let identity: Data
    }

    private let account = VMGuestAccount(
        fullName: "Developer Tools Proof", username: "toolsproof", installGuestAutomatically: true)
    private let name = "AgentVM Proof — Guest Password Copy"

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "keychain"))
    func opensPreparedGuestForPasswordCopy() async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let (work, leases) = try await seed.workingCopy(
            for: .passwordCopy, guestAccount: account, requireExisting: true)
        defer { for lease in leases.reversed() { lease.release() } }
        let checkpoint = try #require(try work.reservation())
        var record = try #require(try work.preparedVM(matching: checkpoint))
        let verification = VMRuntime(library: work.library, record: record)
        let journal = try #require(try verification.readGuestSetupJournal())
        try #require(journal.provesRetirement && verification.hasCleanShutdown(bootID: journal.request.bootID))
        let leasesForEdit = try verification.lockStoppedRecord(busy: "The prepared password proof VM is running.")
        record.guestAccount = nil
        record.networkOnStart = false
        do {
            defer { for lease in leasesForEdit.reversed() { lease.release() } }
            try work.library.write(record, to: verification.directory.appending(path: "vm.json"))
        }
        var options = VMCloneOptions(vm: record)
        options.name = name
        let clone = try await VMCloneStore(library: work.library).createVM(from: record, options: options)
        try work.library.write(
            Copy(id: clone.id, identity: work.machineIdentifier(of: clone.id)),
            to: work.library.root.appending(path: "guest-password-copy.json"))
        let runtime = VMRuntime(library: work.library, record: clone)
        let saved = try VMAdministratorKeychain.Subject(vm: clone).target(in: work.library)
        let credential = try VMAdministratorKeychain.Credential(
            username: account.username, password: VMDeveloperToolsProofTests.savedAdministratorProofPassword)
        try VMAdministratorKeychain(target: saved).save(credential)
        try await bootAndWait(runtime)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "keychain"))
    func reopensSavedGuestForPasswordCopy() async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let work = try seed.openOwnedWorkspace(.passwordCopy)
        let record = try proofClone(in: work)
        let target = try VMAdministratorKeychain.Subject(vm: record).target(in: work.library)
        let username = try VMAdministratorKeychain(target: target).savedUsername()
        try #require(username == account.username)
        try await bootAndWait(.init(library: work.library, record: record))
    }

    private func bootAndWait(_ runtime: VMRuntime) async throws {
        let boot = try await runtime.start(showConsole: true, offline: true)
        let deadline = ContinuousClock.now + .seconds(35)
        while .now < deadline {
            if let status = runtime.status(), status.id == boot.id, status.guestIsConnected() {
                try #require(!status.networkConnected)
                return
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw AgentVMError("The prepared password proof guest has not connected.")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "keychain"))
    func removesStoppedPasswordCopyProof() throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let work = try seed.openOwnedWorkspace(.passwordCopy)
        let checkpoint = try #require(try work.reservation())
        let clone = try proofClone(in: work)
        try work.removeVerifiedLibrary(matching: checkpoint, clone: clone) {
            let record = try proofClone(in: work)
            try #require(record == clone && record.id != checkpoint.vmID)
            let target = try VMAdministratorKeychain.Subject(vm: record).target(in: work.library)
            let store = VMAdministratorKeychain(target: target)
            if let username = try store.savedUsername() { try #require(username == account.username) }
            try store.forget()
        }
    }

    private func proofClone(in work: AssistedRestoreCheckpoint) throws -> VMRecord {
        let copy = try work.library.read(Copy.self, from: work.library.root.appending(path: "guest-password-copy.json"))
        let clone = try #require(try work.library.records().first { $0.id == copy.id && $0.name == name })
        try #require(try work.machineIdentifier(of: clone.id) == copy.identity)
        return clone
    }
}
