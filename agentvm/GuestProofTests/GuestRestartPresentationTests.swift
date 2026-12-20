import Foundation
import Testing

@testable import AgentVM

struct GuestRestartPresentationTests {
    @Test func remembersLaterAndKeepsVerificationQuietOnANewBoot() throws {
        let suite = "local.agentctl.AgentVM.Guest-restart-proof.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = UUID()
        let next = UUID()
        var plan = GuestSetupPlan(
            id: UUID(), bootID: UUID(), steps: [.init(id: .guest, status: .complete)],
            restart: .init())
        let presentation = GuestRestartPresentation(preferences: defaults)
        #expect(!presentation.shouldOpenSetup(plan, guestBoot: first, consoleUser: 501))
        plan.restart = .init(baselineGuestBoot: first, baselineConsoleUser: 501)
        presentation.update(plan)
        #expect(presentation.shouldOpenSetup(plan, guestBoot: first))
        #expect(!presentation.suppressWelcome(guestBoot: first))
        #expect(!presentation.shouldOpenSetup(plan, guestBoot: next))
        #expect(presentation.shouldOpenSetup(plan, guestBoot: next, consoleUser: 502))
        #expect(presentation.suppressWelcome(guestBoot: next))
        presentation.deferRestart(for: plan, guestBoot: first)
        let reopened = GuestRestartPresentation(preferences: defaults)
        #expect(!reopened.shouldOpenSetup(plan, guestBoot: first))
        #expect(reopened.suppressWelcome(guestBoot: first))
        plan.restart?.verified = true
        reopened.update(plan)
        #expect(!reopened.shouldOpenSetup(plan, guestBoot: next))
        #expect(reopened.suppressWelcome(guestBoot: next))
    }

    @Test func restartActionIsAvailableOnlyAfterTheHostAcknowledgesTheCurrentBoot() {
        let boot = UUID()
        var plan = GuestSetupPlan(
            id: UUID(), bootID: UUID(), steps: [.init(id: .guest, status: .complete)], restart: .init())
        #expect(nextAction(plan, guestBoot: boot) == .verifyingRestart)
        plan.restart?.baselineGuestBoot = boot
        #expect(nextAction(plan, guestBoot: boot) == .restart)
        #expect(nextAction(plan, guestBoot: UUID()) == .verifyingRestart)
        plan.restart?.baselineConsoleUser = 501
        #expect(nextAction(plan, guestBoot: boot, consoleUser: 502) == .returnToSetupAccount)
        plan.restart?.verified = true
        #expect(nextAction(plan, guestBoot: UUID()) == nil)
    }

    private func nextAction(
        _ plan: GuestSetupPlan, guestBoot: UUID, consoleUser: UInt32? = nil
    ) -> GuestSetupPlan.NextAction? {
        plan.nextAction(
            connected: true, additionalFilesAvailable: false, adHocInstallInProgress: false,
            guestBoot: guestBoot, consoleUser: consoleUser)
    }
}
