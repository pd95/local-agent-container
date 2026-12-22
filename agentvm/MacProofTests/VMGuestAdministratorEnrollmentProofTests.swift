import Foundation
import Testing

@testable import AgentVM

@MainActor
struct VMGuestAdministratorEnrollmentProofTests {
    private struct Copy: Codable {
        let id: UUID
        let identity: Data
    }

    private let name = "AgentVM Proof — Guest Password Enrollment"
    private let username = "toolsproof"

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "keychain"))
    func opensOfflineGuestWithAnOptionalPasswordStep() async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let work = try seed.openOwnedWorkspace(.administratorEnrollment)
        let checkpoint = try #require(try work.reservation())
        var source = try #require(try work.preparedVM(matching: checkpoint))
        let runtime = VMRuntime(library: work.library, record: source)
        let journal = try #require(try runtime.readGuestSetupJournal())
        try #require(journal.provesRetirement && runtime.hasCleanShutdown(bootID: journal.request.bootID))
        let sourceLocks = try runtime.lockStoppedRecord(busy: "The proof source is running.")
        source.guestAccount = nil
        do {
            defer { for lock in sourceLocks.reversed() { lock.release() } }
            try work.library.write(source, to: runtime.directory.appending(path: "vm.json"))
        }
        var options = VMCloneOptions(vm: source)
        options.name = name
        var clone = try await VMCloneStore(library: work.library).createVM(from: source, options: options)
        let plan = try VMSetupPlan(id: UUID(), installers: nil)
        let cloneDirectory = work.library.instance(clone.id)
        let cloneRuntime = VMRuntime(library: work.library, record: clone)
        let cloneLocks = try cloneRuntime.lockStoppedRecord(busy: "The proof clone is running.")
        clone.setupPlan = plan
        clone.networkOnStart = false
        do {
            defer { for lock in cloneLocks.reversed() { lock.release() } }
            var progress = VMSetupProgress(plan: plan, supportsGuest: true)
            progress.completeAccount(guest: true)
            progress.restart = VMSetupRestart()
            try work.library.write(progress, to: cloneDirectory.appending(path: VMSetupProgress.filename))
            try work.library.write(clone, to: cloneDirectory.appending(path: "vm.json"))
            let copy = Copy(id: clone.id, identity: try work.machineIdentifier(of: clone.id))
            try work.library.write(copy, to: witness(work))
        }
        try #require(try store(for: clone, in: work).savedUsername() == nil)
        let reopened = VMRuntime(library: work.library, record: clone)
        let boot = try await reopened.start(showConsole: true, offline: true)
        let deadline = ContinuousClock.now + .seconds(40)
        while .now < deadline {
            if let status = reopened.status(), status.id == boot.id, status.guestIsConnected() {
                try #require(!status.networkConnected)
                return
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw AgentVMError("The password enrollment proof Guest did not connect.")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "keychain"))
    func verifiesDecliningLeavesTheVMWithoutASavedPassword() throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let work = try seed.openOwnedWorkspace(.administratorEnrollment)
        let clone = try proofClone(in: work)
        #expect(try store(for: clone, in: work).savedUsername() == nil)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "keychain"))
    func verifiesTheApprovedPasswordInTheVMKeychainEntry() throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let work = try seed.openOwnedWorkspace(.administratorEnrollment)
        let clone = try proofClone(in: work)
        let entry = try #require(try store(for: clone, in: work).read())
        #expect(entry.username == username)
        let matches = entry.password == VMDeveloperToolsProofTests.savedAdministratorProofPassword
        #expect(matches)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "keychain"))
    func removesStoppedGuestAdministratorEnrollmentProof() throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let work = try seed.openOwnedWorkspace(.administratorEnrollment)
        let checkpoint = try #require(try work.reservation())
        let clone = try proofClone(in: work)
        try work.removeVerifiedLibrary(matching: checkpoint, clone: clone) {
            let store = try store(for: clone, in: work)
            if let saved = try store.savedUsername() { try #require(saved == username) }
            try store.forget()
        }
    }

    private func proofClone(in work: AssistedRestoreCheckpoint) throws -> VMRecord {
        let copy = try work.library.read(Copy.self, from: witness(work))
        let clone = try #require(try work.library.records().first { $0.id == copy.id && $0.name == name })
        try #require(try work.machineIdentifier(of: clone.id) == copy.identity)
        return clone
    }

    private func witness(_ work: AssistedRestoreCheckpoint) -> URL {
        work.library.root.appending(path: "administrator-enrollment-proof.json")
    }

    private func store(for vm: VMRecord, in work: AssistedRestoreCheckpoint) throws -> VMAdministratorKeychain {
        try VMAdministratorKeychain(target: VMAdministratorKeychain.Subject(vm: vm).target(in: work.library))
    }
}
