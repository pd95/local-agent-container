import Foundation
import Testing

@testable import AgentVM

struct GuestSetupNextActionTests {
    @Test func queueStatusAndMountedFilesKeepIndependentActions() {
        let plan = GuestSetupPlan(
            id: UUID(), bootID: UUID(), steps: [.init(id: .software, status: .waitingForGuest)])
        #expect(nextAction(for: plan) == .waitingForInstallation)
        let files = GuestSetupPlan(
            id: plan.id, bootID: plan.bootID,
            steps: [.init(id: .software, status: .paused), .init(id: .additionalFiles, status: .pending)],
            additionalFilesMounted: true)
        #expect(nextAction(for: files) == .additionalFiles)
        #expect(nextAction(for: files, filesVisible: false) == .retryInManager)
    }

    @Test func waitsForTheSavedMountAndDoesNotInterruptAnotherInstallation() {
        let plan = GuestSetupPlan(id: UUID(), bootID: UUID(), steps: [.init(id: .additionalFiles, status: .pending)])
        #expect(nextAction(for: plan, adHocInstallInProgress: true) == nil)
        #expect(nextAction(for: plan) == .waitingForFiles)
        #expect(nextAction(for: plan, connected: false) == .reconnect)
        let complete = GuestSetupPlan(
            id: plan.id, bootID: plan.bootID, steps: [.init(id: .additionalFiles, status: .complete)])
        #expect(nextAction(for: complete) == nil)
    }

    @Test func promptsForUnattendedUseBeforeRestartWithoutChangingTheSavedSteps() {
        let plan = GuestSetupPlan(
            id: UUID(), bootID: UUID(), steps: [.init(id: .guest, status: .complete)], restart: .init(),
            unattendedUse: .pending)
        #expect(nextAction(for: plan) == .unattendedUse)
        #expect(plan.steps.map(\.id) == [.guest])
        #expect(plan.checklist.map(\.id) == [.guest, .unattendedUse, .restart])

        var kept = plan
        kept.unattendedUse = .keptCurrent
        let guestBoot = UUID()
        kept.restart?.baselineGuestBoot = guestBoot
        #expect(
            kept.nextAction(
                connected: true, additionalFilesAvailable: true, adHocInstallInProgress: false, guestBoot: guestBoot)
                == .restart)
        #expect(kept.checklist.first { $0.id == .unattendedUse }?.detail == "Used current settings")
    }

    private func nextAction(
        for plan: GuestSetupPlan, connected: Bool = true, filesVisible: Bool = true,
        adHocInstallInProgress: Bool = false
    ) -> GuestSetupPlan.NextAction? {
        plan.nextAction(
            connected: connected, additionalFilesAvailable: filesVisible,
            adHocInstallInProgress: adHocInstallInProgress)
    }
}
