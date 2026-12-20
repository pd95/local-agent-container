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

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "keychain"))
    func reopensSavedGuestWithDisplayProofPage() async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let work = try seed.openOwnedWorkspace(.passwordCopy)
        var record = try proofClone(in: work)
        guard record.sharedFolders?.isEmpty != false else {
            throw AgentVMError("The display proof VM already has shared folders.")
        }
        let runtime = VMRuntime(library: work.library, record: record)
        let locks = try runtime.lockStoppedRecord(busy: "The display proof VM is running.")
        do {
            defer { for lock in locks.reversed() { lock.release() } }
            let folder = work.library.root.appending(path: "Display Proof", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let report = """
                <!doctype html>
                <meta charset="utf-8">
                <title>AgentVM display proof</title>
                <h1>Guest display</h1>
                <p id="dimensions"></p>
                <script>
                  const scale = window.devicePixelRatio;
                  document.querySelector("#dimensions").textContent =
                    `${screen.width} × ${screen.height} logical points, ${scale}× backing scale`;
                </script>
                """
            try Data(report.utf8).write(to: folder.appending(path: "Guest Display.html"), options: .withoutOverwriting)
            record.sharedFolders = [try VMSharedFolder(directory: folder)]
            try work.library.write(record, to: runtime.directory.appending(path: "vm.json"))
        }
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
