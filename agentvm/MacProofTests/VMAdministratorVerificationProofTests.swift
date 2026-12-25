import Foundation
import Testing

@testable import AgentVM

@MainActor
struct VMAdministratorVerificationProofTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "keychain"))
    func verifiesAndReplacesSavedAdministratorOffline() async throws {
        try #require(VMAdministratorKeychain.accessGroup != nil, "Use a signed Keychain-enabled build.")
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let account = VMGuestAccount(
            fullName: "Administrator Verification Proof", username: "adminproof", installGuestAutomatically: true)
        let (work, leases) = try await seed.workingCopy(for: .administratorVerification, guestAccount: account)
        defer { for lease in leases.reversed() { lease.release() } }
        let checkpoint = try #require(try work.reservation())
        let source = try #require(try work.preparedVM(matching: checkpoint))
        let runtime = VMRuntime(library: work.library, record: source)
        let password = UUID().uuidString + "aA7!"
        let progress = RestoreProofProgress()
        progress.title = "Preparing an offline administrator proof…"
        progress.show()
        defer { progress.close() }
        _ = try await VMGuestSetupCoordinator(runtime: runtime).runAutomaticSetup(
            password: password, until: .retired
        ) { phase in progress.title = phase.rawValue }
        let donor = try VMGuestCommandProofTests().useRetiredDonor(runtime, work: work, matching: checkpoint)
        var options = VMCloneOptions(vm: donor)
        options.name = "AgentVM Proof — Administrator Verification"
        let record = try await VMCloneStore(library: work.library).createVM(from: donor, options: options)
        let ordinary = VMRuntime(library: work.library, record: record)
        let target = try VMAdministratorKeychain.Subject(vm: record).target(in: work.library)
        let store = VMAdministratorKeychain(target: target)
        try #require(try store.summary() == nil)
        let boot = try await ordinary.start(showConsole: false, offline: true, guestCommands: false)
        progress.title = "Checking saved administrator verification…"
        let current = try await waitForAdministrator(ordinary, boot: boot, saved: false)
        let correct = try VMAdministratorKeychain.Credential(username: account.username, password: password)
        let wrong = try VMAdministratorKeychain.Credential(username: account.username, password: UUID().uuidString)
        let saved = try await VMGuestAdministrator.verify(vm: record.id, boot: current, candidate: correct)
        try #require(saved == .verified)
        let verified = try await waitForAdministrator(ordinary, boot: boot, saved: true)
        guard let before = try store.entry() else { throw AgentVMError("The verified entry is missing.") }
        let accountID = try #require(verified.administrator?.account.accountID)
        try #require(before.summary.accountID == accountID)
        let rejected = try await VMGuestAdministrator.verify(vm: record.id, boot: verified, candidate: wrong)
        try #require(rejected == .rejected && (try store.isCurrent(before)))
        let checked = try await VMGuestAdministrator.verify(vm: record.id, boot: verified)
        try #require(checked == .verified)
        let rechecked = try #require(try store.entry())
        try #require(rechecked.summary.accountID == accountID && rechecked.generation != before.generation)
        try store.replace(wrong, ifCurrent: rechecked, accountID: accountID)
        let stale = try await waitForAdministrator(ordinary, boot: boot, saved: true)
        let staleResult = try await VMGuestAdministrator.verify(vm: record.id, boot: stale)
        try #require(staleResult == .rejected)
        let rejectedEntry = try await waitForAdministrator(ordinary, boot: boot, saved: true)
        try #require(try store.summary()?.inherited == true)
        let repaired = try await VMGuestAdministrator.verify(vm: record.id, boot: rejectedEntry, candidate: correct)
        try #require(repaired == .verified)
        guard let final = try store.entry() else { throw AgentVMError("The replacement entry is missing.") }
        let restored = final.credential.password.utf8.elementsEqual(password.utf8)
        try #require(restored && final.summary.accountID == accountID && !final.summary.inherited)
        try ordinary.request(.stop, boot: boot)
        try await ordinary.waitForCleanShutdown(bootID: boot.id)
        try work.removeVerifiedLibrary(matching: checkpoint, clone: record) {
            guard try store.isCurrent(final) else { throw VMAdministratorKeychain.Failure.changed }
            try store.forget()
        }
    }

    private func waitForAdministrator(_ runtime: VMRuntime, boot: VMBoot, saved: Bool) async throws -> VMBoot {
        let deadline = ContinuousClock.now + .seconds(75)
        let target = try VMAdministratorKeychain.Subject(vm: runtime.record).target(in: runtime.library)
        let store = VMAdministratorKeychain(target: target)
        while .now < deadline {
            let current = try #require(runtime.status())
            try #require(current.id == boot.id && !current.networkConnected && current.guestCommandSocket == nil)
            if current.guestIsConnected(), let status = current.administrator, status.saved == saved,
                status.generation == (try store.summary()?.generation)
            {
                return current
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw AgentVMError("The disposable guest did not report administrator availability.")
    }
}
