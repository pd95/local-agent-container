import Foundation
import Testing

@testable import AgentVM

struct VMSetupRestartTests {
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
}
