import Foundation
import Testing

@testable import AgentVM

@MainActor
struct VMGuestSetupJournalTests {
    @Test func preservesLegacyAccountSettingsAndRejectsConflictingAutomaticSetup() throws {
        let legacy = Data(#"{"fullName":"Local Guest","username":"localguest","remoteLogin":true}"#.utf8)
        var account = try JSONDecoder().decode(VMGuestAccount.self, from: legacy)
        #expect(account.installGuestAutomatically == nil)
        #expect(account.remoteLogin)
        try account.validateAutomaticSetup()
        account.installGuestAutomatically = true
        #expect(throws: AgentVMError.self) { try account.validateAutomaticSetup() }
        account.remoteLogin = false
        try account.validateAutomaticSetup()
        let badName = VMGuestAccount(fullName: "Local Guest", username: "-guest", installGuestAutomatically: true)
        #expect(throws: AgentVMError.self) { try badName.validateAutomaticSetup() }
    }

    @Test func ordinaryStartAndBaseSaveRequireMatchingVerifiedSetup() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "avm-auto-setup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = VMLibrary(root: root)
        try library.prepare()
        let account = VMGuestAccount(
            fullName: "Guest Administrator", username: "guestadmin", installGuestAutomatically: true)
        let stage = root.appending(path: "stage", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
        let identity = Data("restored VM identity".utf8)
        try identity.write(to: stage.appending(path: "identity"))
        let record = try library.publish(
            VMRecord(
                id: UUID(), name: "Automatic Setup", release: "27.3", build: "proof", diskGiB: 1,
                cpuCount: 4, memoryGiB: 8, guestAccount: account), from: stage)
        let runtime = VMRuntime(library: library, record: record)
        let blocked = "Finish automatic guest setup before starting or saving this VM."

        await checkGates(runtime, start: blocked, save: blocked)
        try Data("incomplete write".utf8).write(to: runtime.guestSetupJournal)
        await checkGates(runtime, start: blocked, save: blocked)

        let request = GuestSSHBootstrapRequest(
            vmID: record.id, bootID: UUID(), nonce: UUID(), username: account.username)
        let coordinator = VMGuestSetupCoordinator(runtime: runtime)
        let unclaimed = VMGuestSetupJournal(phase: .installing, machineIdentifier: identity, request: request)
        try library.write(unclaimed, to: runtime.guestSetupJournal)
        let needsPassword = await #expect(throws: AgentVMError.self) {
            try await coordinator.runAutomaticSetup(password: nil) { _ in }
        }
        #expect(needsPassword?.message == "Enter the guest password to finish automatic setup.")
        try runtime.recordPrivateSetupClaim(bootID: request.bootID)
        let isIsolated = await #expect(throws: AgentVMError.self) {
            try await coordinator.runAutomaticSetup(password: nil) { _ in }
        }
        #expect(isIsolated?.message == "This VM may have started with temporary SSH and needs isolated recovery.")

        let retirement = GuestSSHBootstrapReceipt(
            request: request, kernelBootID: UUID(), installed: true, remoteLoginOff: true)
        let pending = VMGuestSetupJournal(
            phase: .retired, machineIdentifier: identity, request: request, firstBootClaimed: true,
            retirement: retirement)
        let otherMachine = VMGuestSetupJournal(
            phase: .verified, machineIdentifier: Data("other identity".utf8), request: request,
            firstBootClaimed: true, retirement: retirement, coldBootID: UUID())
        var verified = VMGuestSetupJournal(
            phase: .verified, machineIdentifier: identity, request: request, firstBootClaimed: true,
            retirement: retirement, coldBootID: UUID())
        var replay = verified
        replay.coldBootID = request.bootID
        for journal in [pending, otherMachine, replay] {
            try library.write(journal, to: runtime.guestSetupJournal)
            await checkGates(runtime, start: blocked, save: blocked)
        }

        let unrelated = GuestSSHBootstrapRequest(
            vmID: record.id, bootID: request.bootID, nonce: UUID(), username: account.username)
        let mismatched = GuestSSHBootstrapReceipt(
            request: unrelated, kernelBootID: UUID(), installed: true, remoteLoginOff: true)
        verified.retirement = mismatched
        try library.write(verified, to: runtime.guestSetupJournal)
        await checkGates(runtime, start: blocked, save: blocked)

        verified.retirement = retirement
        try library.write(verified, to: runtime.guestSetupJournal)
        await checkGates(
            runtime, start: "Enter the guest administrator password to finish the first startup.",
            save: "Start this VM and shut it down normally before saving it as a base.")
    }

    @Test func permitsInstallerPromotionOnlyForTheExactDetachedVerificationBoot() {
        let request = GuestSSHBootstrapRequest(vmID: UUID(), bootID: UUID(), nonce: UUID(), username: "guestadmin")
        let receipt = GuestSSHBootstrapReceipt(
            request: request, kernelBootID: UUID(), installed: true, remoteLoginOff: true)
        let coldBoot = UUID()
        var boot = VMBoot(id: coldBoot, networkConnected: false)
        var journal = VMGuestSetupJournal(
            phase: .retired, machineIdentifier: Data("proof".utf8), request: request, firstBootClaimed: true,
            retirement: receipt, coldBootID: coldBoot)
        #expect(!boot.hasVerifiedGuestSetup(journal))
        journal.phase = .verified
        #expect(!boot.hasVerifiedGuestSetup(journal))
        boot.privateSetupEnded = true
        #expect(boot.hasVerifiedGuestSetup(journal))
        journal.coldBootID = UUID()
        #expect(!boot.hasVerifiedGuestSetup(journal))
        journal.coldBootID = coldBoot
        journal.retirement = nil
        #expect(!boot.hasVerifiedGuestSetup(journal))
    }

    private func checkGates(_ runtime: VMRuntime, start: String, save: String) async {
        let startError = await #expect(throws: AgentVMError.self) {
            try await runtime.start(showConsole: false)
        }
        #expect(startError?.message == start)
        let saveError = #expect(throws: AgentVMError.self) {
            try VMBaseStore(library: runtime.library).save(source: runtime.record, name: "Guest Base")
        }
        #expect(saveError?.message == save)
    }
}
