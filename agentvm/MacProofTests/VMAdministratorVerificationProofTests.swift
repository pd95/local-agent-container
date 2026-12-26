import Foundation
import Testing

@testable import AgentVM

@MainActor
struct VMAdministratorVerificationProofTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "keychain"))
    func distinguishesFreshAccountsWithIdenticalShortNames() async throws {
        try #require(VMAdministratorKeychain.accessGroup != nil)
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let account = VMGuestAccount(
            fullName: "Administrator Identity Proof", username: "identityproof", installGuestAutomatically: true)
        let progress = RestoreProofProgress()
        progress.show()
        defer { progress.close() }
        var previous: (GuestAdministratorVerification.Account, VMAdministratorKeychain.Credential)?
        for round in 1...2 {
            let (work, leases) = try await seed.workingCopy(for: .administratorVerification, guestAccount: account)
            defer { for lease in leases.reversed() { lease.release() } }
            let checkpoint = try #require(try work.reservation())
            let source = try #require(try work.preparedVM(matching: checkpoint))
            let runtime = VMRuntime(library: work.library, record: source)
            let password = UUID().uuidString + "aA7!"
            let candidate = try VMAdministratorKeychain.Credential(username: account.username, password: password)
            _ = try await VMGuestSetupCoordinator(runtime: runtime).runAutomaticSetup(
                password: password, until: .retired
            ) { phase in progress.title = "Account \(round) · \(phase.rawValue)" }
            let donor = try VMGuestCommandProofTests().useRetiredDonor(runtime, work: work, matching: checkpoint)
            var options = VMCloneOptions(vm: donor)
            options.name = "AgentVM Proof — New Account \(round)"
            let record = try await VMCloneStore(library: work.library).createVM(from: donor, options: options)
            let ordinary = VMRuntime(library: work.library, record: record)
            let store = try store(for: .init(vm: record), in: work.library)
            try #require(try store.summary() == nil)
            var owned: VMAdministratorKeychain.Entry?
            defer {
                do {
                    try work.removeVerifiedLibrary(matching: checkpoint, clone: record) {
                        if let owned {
                            guard try store.isCurrent(owned) else { throw VMAdministratorKeychain.Failure.changed }
                            try store.forget()
                        }
                    }
                } catch {
                    Issue.record("Could not remove the isolated account proof. \(error.localizedDescription)")
                }
            }
            if let previous {
                try #require(try store.addIfAbsent(previous.1, accountID: previous.0.accountID, inherited: true))
                owned = try store.entry()
            }
            let boot = try await ordinary.start(showConsole: false, offline: true, guestCommands: false)
            do {
                var current = try await waitForAdministrator(ordinary, boot: boot, saved: false)
                let identity = try #require(current.administrator?.account)
                let id = try #require(identity.accountID)
                if let previous {
                    try #require(identity.username == previous.0.username)
                    try #require(identity.session.user == previous.0.session.user)
                    try #require(id != previous.0.accountID)
                    let stale = try #require(owned)
                    try #require(stale.summary.inherited && stale.generation == current.administrator?.generation)
                    try #require(!stale.summary.matches(identity))
                    var blocked = false
                    do {
                        _ = try await VMGuestAdministrator.verify(vm: record.id, boot: current)
                    } catch VMAdministratorKeychain.Failure.changed {
                        blocked = true
                    }
                    try #require(blocked && (try store.isCurrent(stale)))
                    current = try await waitForAdministrator(ordinary, boot: boot, saved: false)
                    try #require(current.administrator?.account == identity)
                }
                let result = try await VMGuestAdministrator.verify(vm: record.id, boot: current, candidate: candidate)
                try #require(result == .verified)
                owned = try store.entry()
                try #require(owned?.summary.accountID == id && owned?.summary.inherited == false)
                let verified = try await waitForAdministrator(ordinary, boot: boot, saved: true)
                let checked = try await VMGuestAdministrator.verify(vm: record.id, boot: verified)
                try #require(checked == .verified)
                owned = try store.entry()
                try #require(owned != nil)
                previous = (identity, candidate)
            } catch let failure {
                do {
                    try ordinary.request(.stop, boot: boot)
                    try await ordinary.waitForCleanShutdown(bootID: boot.id)
                } catch {
                    Issue.record("Could not stop the disposable guest. \(error.localizedDescription)")
                }
                throw failure
            }
            try ordinary.request(.stop, boot: boot)
            try await ordinary.waitForCleanShutdown(bootID: boot.id)
        }
    }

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

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "keychain"))
    func copiesOnlyTheVerifiedAdministratorFromTheSelectedDisk() async throws {
        try #require(VMAdministratorKeychain.accessGroup != nil)
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let account = VMGuestAccount(
            fullName: "Administrator Inheritance Proof", username: "inheritproof", installGuestAutomatically: true)
        let (work, leases) = try await seed.workingCopy(for: .administratorInheritance, guestAccount: account)
        defer { for lease in leases.reversed() { lease.release() } }
        let checkpoint = try #require(try work.reservation())
        let source = try #require(try work.preparedVM(matching: checkpoint))
        let library = work.library
        let runtime = VMRuntime(library: library, record: source)
        let password = UUID().uuidString + "aA7!"
        let progress = RestoreProofProgress()
        progress.title = "Preparing a disposable administrator inheritance proof…"
        progress.show()
        defer { progress.close() }
        var records = [source]
        var revisions: [VMBaseRevision] = []
        var stores: [VMAdministratorKeychain] = []
        defer {
            for store in stores { try? store.forget() }
            try? work.removeCloneWorkspace(
                matching: checkpoint, records: records, revisions: revisions, workspace: .administratorInheritance)
        }
        _ = try await VMGuestSetupCoordinator(runtime: runtime).runAutomaticSetup(
            password: password, until: .retired
        ) { phase in progress.title = phase.rawValue }
        let donor = try VMGuestCommandProofTests().useRetiredDonor(runtime, work: work, matching: checkpoint)
        records = [donor]
        let original = try store(for: .init(vm: donor), in: library)
        try #require(try original.summary() == nil, "The proof donor already has an administrator entry.")
        stores.append(original)
        let candidate = try VMAdministratorKeychain.Credential(username: account.username, password: password)
        let verified = try await check(donor, in: library, candidate: candidate)
        let accountID = try #require(verified.accountID)
        let clones = VMCloneStore(library: library)
        let bases = VMBaseStore(library: library)
        progress.title = "Checking direct clones and exact base revisions…"
        var options = VMCloneOptions(vm: donor)
        options.name = "Administrator Copy Proof"
        let copy = try await clones.createVM(from: donor, options: options)
        records.append(copy)
        let copied = try store(for: .init(vm: copy), in: library)
        stores.append(copied)
        try requireCopy(copied, of: verified)
        try copied.forget()
        try #require(try original.summary() == verified)
        let base = try bases.save(source: donor, name: "Administrator Base Proof")
        revisions.append(base)
        let saved = try store(for: .init(base: base), in: library)
        stores.append(saved)
        try requireCopy(saved, of: verified)
        options = VMCloneOptions(base: base)
        options.name = "Administrator Base Clone Proof"
        let clone = try await clones.createVM(from: base, options: options)
        records.append(clone)
        let cloneStore = try store(for: .init(vm: clone), in: library)
        stores.append(cloneStore)
        try requireCopy(cloneStore, of: verified)
        let draft = try await clones.createRefresh(from: base, networkOnStart: false)
        records.append(draft)
        let draftStore = try store(for: .init(vm: draft), in: library)
        stores.append(draftStore)
        try requireCopy(draftStore, of: verified)
        progress.title = "Checking a refresh draft without Guest Commands…"
        let checked = try await check(draft, in: library)
        try #require(checked.accountID == accountID && !checked.inherited)
        let revision = try bases.saveRevision(source: draft, replacing: base)
        revisions.append(revision)
        records[records.count - 1] = try #require(try library.records().first { $0.id == draft.id })
        let revisionStore = try store(for: .init(base: revision), in: library)
        stores.append(revisionStore)
        try requireCopy(revisionStore, of: checked)
        let secondDraft = try await clones.createRefresh(from: revision, networkOnStart: false)
        records.append(secondDraft)
        let secondStore = try store(for: .init(vm: secondDraft), in: library)
        stores.append(secondStore)
        try requireCopy(secondStore, of: checked)
        let secondCheck = try await check(secondDraft, in: library)
        let fork = try bases.save(source: secondDraft, name: "Administrator Fork Proof")
        revisions.append(fork)
        records[records.count - 1] = try #require(try library.records().first { $0.id == secondDraft.id })
        let forkStore = try store(for: .init(base: fork), in: library)
        stores.append(forkStore)
        try requireCopy(forkStore, of: secondCheck)
        try cloneStore.forget()
        var upgrade = VMCloneOptions(upgrading: clone)
        upgrade.name = "Administrator Replacement Proof"
        let replacement = try await clones.prepareUpgrade(from: clone, to: revision, options: upgrade)
        records.append(replacement)
        let replacementStore = try store(for: .init(vm: replacement), in: library)
        stores.append(replacementStore)
        try requireCopy(replacementStore, of: checked)
        try #require(try original.summary() == verified)
        for store in stores { try store.forget() }
        stores.removeAll()
        try work.removeCloneWorkspace(
            matching: checkpoint, records: records, revisions: revisions, workspace: .administratorInheritance)
        records.removeAll()
    }

    private func store(for subject: VMAdministratorKeychain.Subject, in library: VMLibrary) throws
        -> VMAdministratorKeychain
    {
        try VMAdministratorKeychain(target: subject.target(in: library))
    }

    private func requireCopy(_ store: VMAdministratorKeychain, of source: VMAdministratorKeychain.Summary) throws {
        let copy = try #require(try store.summary())
        try #require(copy.accountID == source.accountID && copy.username == source.username)
        try #require(copy.inherited && copy.generation != source.generation)
    }

    private func check(
        _ record: VMRecord, in library: VMLibrary, candidate: VMAdministratorKeychain.Credential? = nil
    ) async throws -> VMAdministratorKeychain.Summary {
        let runtime = VMRuntime(library: library, record: record)
        let boot = try await runtime.start(showConsole: false, offline: true, guestCommands: false)
        let target = try store(for: .init(vm: record), in: library)
        do {
            let current = try await waitForAdministrator(runtime, boot: boot, saved: candidate == nil)
            try #require(current.administrator?.result == nil)
            let result = try await VMGuestAdministrator.verify(vm: record.id, boot: current, candidate: candidate)
            try #require(result == .verified)
        } catch {
            try runtime.request(.stop, boot: boot)
            try await runtime.waitForCleanShutdown(bootID: boot.id)
            throw error
        }
        try runtime.request(.stop, boot: boot)
        try await runtime.waitForCleanShutdown(bootID: boot.id)
        try #require(runtime.hasCleanShutdown(bootID: boot.id))
        if record.refreshSourceRevisionID != nil { try #require(!runtime.refreshIsReadyToSave()) }
        return try #require(try target.summary())
    }

    private func waitForAdministrator(_ runtime: VMRuntime, boot: VMBoot, saved: Bool) async throws -> VMBoot {
        let deadline = ContinuousClock.now + .seconds(75)
        let target = try VMAdministratorKeychain.Subject(vm: runtime.record).target(in: runtime.library)
        let store = VMAdministratorKeychain(target: target)
        while .now < deadline {
            let current = try #require(runtime.status())
            try #require(current.id == boot.id && !current.networkConnected && current.guestCommandSocket == nil)
            if current.guestIsConnected(), current.administratorControl != nil,
                let status = current.administrator, status.canVerify, status.saved == saved,
                status.generation == (try store.summary()?.generation)
            {
                return current
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw AgentVMError("The disposable guest did not report administrator availability.")
    }
}
