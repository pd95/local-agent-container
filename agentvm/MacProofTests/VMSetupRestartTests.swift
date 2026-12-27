import Foundation
import Testing

@testable import AgentVM

struct VMSetupRestartTests {
    @Test func checksCurrentSettingsWithoutOverridingDeliberateChoices() {
        let vm = UUID()
        let session = GuestShutdown.Session(guestBoot: UUID(), user: 501, app: UUID())
        let now = ProcessInfo.processInfo.systemUptime
        var boot = VMBoot(id: UUID(), networkConnected: false)
        boot.lastGuestContact = now
        boot.guestBuildObservedAt = now
        boot.shutdownSession = session
        boot.guestBuild = .init(session: session, installed: .init(identity: Data(repeating: 1, count: 20)))
        boot.sessionSettings = .init(automaticLogin: .thisUser, idleLockPassword: .immediately)
        boot.unattendedUse = .keptCurrent
        #expect(boot.attention(for: vm).isEmpty)
        boot.unattendedUse = .configured
        #expect(boot.attention(for: vm).first?.id.reason == .unattendedUse)
        let notice = boot.attention(for: vm).first
        #expect(notice?.message.contains("expected Never, now Immediately") == true)
        #expect(notice?.message.contains("System Settings → Lock Screen") == true)
        boot.sessionSettings?.idleLockPassword = .never
        #expect(boot.attention(for: vm).isEmpty)
        boot.sessionSettings?.idleLockPassword = .unavailable
        #expect(boot.attention(for: vm).first?.id.reason == .unattendedUse)
        #expect(boot.attention(for: vm).first?.message.contains("System Settings → Lock Screen") == true)
        boot.shutdownSession = .init(guestBoot: session.guestBoot, user: 502, app: UUID())
        #expect(boot.liveSessionSettings() == nil && boot.attention(for: vm).isEmpty)
        boot.shutdownSession = session
        boot.lastGuestContact = nil
        #expect(boot.liveSessionSettings() == nil)
        boot.lastGuestContact = now
        boot.sessionSettings?.displayTurnsOff = -1
        #expect(boot.liveSessionSettings() == nil)
    }

    @Test func waitsForAllOtherStepsAndKeepsItsBaselineAcrossRelaunch() throws {
        let plan = try VMSetupPlan(id: UUID(), installers: nil)
        var progress = VMSetupProgress(plan: plan, supportsGuest: true)
        progress.restart = VMSetupRestart()
        let first = GuestSetupPlan.RestartEvidence(guestBoot: UUID(), consoleUser: 501)
        let root = GuestSetupPlan.RestartEvidence(guestBoot: UUID(), consoleUser: 0)
        progress.observeRestart(first)
        #expect(progress.restart?.baseline == nil)
        progress.completeAccount(guest: true)
        progress.observeRestart(root)
        #expect(progress.restart?.baseline == nil)
        progress.observeRestart(first)
        let saved = try JSONEncoder().encode(progress)
        var reopened = try JSONDecoder().decode(VMSetupProgress.self, from: saved)
        let firstRunner = UUID()
        let newRunner = UUID()
        reopened.observeRestart(first)
        #expect(!reopened.snapshot(bootID: firstRunner).isComplete)
        #expect(!reopened.snapshot(bootID: newRunner).isComplete)
        #expect(reopened.restart?.baseline == first)
    }

    @Test func verifiesAnotherKernelBootForTheSameUserEvenWithTheSameRunner() throws {
        let plan = try VMSetupPlan(id: UUID(), installers: nil)
        var progress = VMSetupProgress(plan: plan, supportsGuest: true)
        progress.completeAccount(guest: true)
        #expect(progress.snapshot(bootID: nil).isComplete)
        progress.restart = VMSetupRestart()
        let first = GuestSetupPlan.RestartEvidence(guestBoot: UUID(), consoleUser: 501)
        let hostBoot = UUID()
        progress.observeRestart(first)
        let nextBoot = UUID()
        progress.observeRestart(.init(guestBoot: nextBoot, consoleUser: 502))
        #expect(!progress.snapshot(bootID: hostBoot).isComplete)
        progress.observeRestart(.init(guestBoot: nextBoot, consoleUser: 501))
        #expect(progress.snapshot(bootID: hostBoot).isComplete)
        #expect(progress.restart?.verifiedGuestBoot == nextBoot)
    }

    @Test func requiresTheSameAccountToHaveBothUnattendedSettingsAfterRestart() throws {
        let plan = try VMSetupPlan(id: UUID(), installers: nil, reviewsUnattendedUse: true)
        var progress = VMSetupProgress(plan: plan, supportsGuest: true)
        progress.completeAccount(guest: true)
        progress.restart = VMSetupRestart()
        let initialBoot = UUID()
        let secondBoot = UUID()
        let thirdBoot = UUID()
        progress.observeRestart(.init(guestBoot: initialBoot, consoleUser: 501, unattendedSettingsReady: false))
        #expect(progress.unattendedUse == .pending)
        #expect(progress.restart?.baseline == nil)
        progress.observeRestart(.init(guestBoot: initialBoot, consoleUser: 501, unattendedSettingsReady: true))
        #expect(progress.unattendedUse == .configured)

        let data = try JSONEncoder().encode(progress)
        var reopened = try JSONDecoder().decode(VMSetupProgress.self, from: data)
        reopened.observeRestart(.init(guestBoot: secondBoot, consoleUser: 502, unattendedSettingsReady: true))
        reopened.observeRestart(.init(guestBoot: secondBoot, consoleUser: 501))
        #expect(reopened.restart?.baseline?.guestBoot == initialBoot)
        #expect(!reopened.snapshot(bootID: nil).isComplete)

        reopened.observeRestart(.init(guestBoot: secondBoot, consoleUser: 501, unattendedSettingsReady: false))
        #expect(reopened.unattendedUse == .pending)
        #expect(reopened.restart?.baseline == nil)
        #expect(reopened.snapshot(bootID: nil).restart?.baselineConsoleUser == 501)
        reopened.observeRestart(.init(guestBoot: secondBoot, consoleUser: 502, unattendedSettingsReady: true))
        reopened.keepCurrentUnattendedSettings(consoleUser: 502)
        #expect(reopened.unattendedUse == .pending)
        reopened.observeRestart(.init(guestBoot: secondBoot, consoleUser: 501, unattendedSettingsReady: true))
        #expect(reopened.restart?.baseline?.guestBoot == secondBoot)
        #expect(!reopened.snapshot(bootID: nil).isComplete)
        reopened.observeRestart(.init(guestBoot: thirdBoot, consoleUser: 501, unattendedSettingsReady: true))
        #expect(reopened.snapshot(bootID: nil).isComplete)
    }

    @Test func keepingCurrentSettingsStillRequiresRestartAndDoesNotChangeLegacyPlans() throws {
        let plan = try VMSetupPlan(id: UUID(), installers: nil, reviewsUnattendedUse: true)
        var progress = VMSetupProgress(plan: plan, supportsGuest: true)
        progress.restart = VMSetupRestart()
        progress.keepCurrentUnattendedSettings()
        #expect(progress.unattendedUse == .pending)
        progress.completeAccount(guest: true)
        progress.keepCurrentUnattendedSettings()
        #expect(progress.unattendedUse == .keptCurrent)
        let first = GuestSetupPlan.RestartEvidence(guestBoot: UUID(), consoleUser: 501)
        progress.observeRestart(first)
        #expect(!progress.snapshot(bootID: nil).isComplete)
        progress.observeRestart(.init(guestBoot: UUID(), consoleUser: 501, unattendedSettingsReady: false))
        #expect(progress.snapshot(bootID: nil).isComplete)

        let legacy = try VMSetupPlan(id: UUID(), installers: nil)
        var existing = VMSetupProgress(plan: legacy, supportsGuest: true)
        existing.completeAccount(guest: true)
        existing.restart = VMSetupRestart()
        existing.keepCurrentUnattendedSettings()
        existing.observeRestart(first)
        #expect(existing.unattendedUse == nil)
        #expect(existing.restart?.baseline == first)
    }

    @Test func onlyAnUnadoptedPlanCanUseTheLegacyGuestFallback() throws {
        let plan = try VMSetupPlan(id: UUID(), installers: nil, reviewsUnattendedUse: true)
        var progress = VMSetupProgress(plan: plan, supportsGuest: true)
        progress.completeAccount(guest: true)
        progress.restart = VMSetupRestart()
        progress.observeUnattendedSupport(nil)
        #expect(progress.unattendedUse == .pending)
        var legacy = progress
        legacy.observeUnattendedSupport(false)
        #expect(legacy.unattendedUse == .keptCurrent)

        progress.observeUnattendedSupport(true)
        progress.observeUnattendedSupport(false)
        #expect(progress.unattendedUse == .pending)
        progress.observeRestart(.init(guestBoot: UUID(), consoleUser: 501, unattendedSettingsReady: true))
        progress.observeUnattendedSupport(false)
        progress.observeRestart(.init(guestBoot: UUID(), consoleUser: 501))
        #expect(progress.unattendedUse == .configured)
        #expect(!progress.snapshot(bootID: nil).isComplete)
    }
}
