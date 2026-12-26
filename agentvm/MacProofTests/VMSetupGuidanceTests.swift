import Foundation
import Testing

@testable import AgentVM

struct VMSetupGuidanceTests {
    private let record = VMRecord(
        id: UUID(), name: "Setup guidance", release: "27.3", build: "26C62", diskGiB: 64, cpuCount: 4, memoryGiB: 8)

    @Test func stoppedPlanShowsHowToStartOrRetry() {
        let pending = GuestSetupPlan(
            id: UUID(), bootID: nil, steps: [.init(id: .software, status: .waitingForGuest)])
        let next = VMSetupGuidance.next(for: pending, boot: nil, record: record, canRetry: true)
        #expect(next?.title == "Start the VM to Continue Setup")

        let paused = GuestSetupPlan(
            id: UUID(), bootID: nil, steps: [.init(id: .additionalFiles, status: .paused)])
        let retry = VMSetupGuidance.next(for: paused, boot: nil, record: record, canRetry: true)
        #expect(retry?.title == "Retry Setup")
        #expect(retry?.step == .additionalFiles)
    }

    @Test func mountedFilesCanBeCompletedBeforeARequiredShutdown() {
        let boot = VMBoot(id: UUID(), networkConnected: false)
        let steps: [GuestSetupPlan.Entry] = [
            .init(id: .software, status: .waitingForGuest), .init(id: .additionalFiles, status: .pending),
        ]
        let plan = GuestSetupPlan(
            id: UUID(), bootID: boot.id, steps: steps, additionalFilesMounted: true)
        #expect(VMSetupGuidance.next(for: plan, boot: boot, record: record, canRetry: false)?.step == .additionalFiles)
    }

    @Test func stoppedOlderGuestCanConfirmAdministratorSetup() {
        let oldGuest = VMRecord(
            id: UUID(), name: "Older guest", release: "14.6.1", build: "23G93", diskGiB: 64, cpuCount: 4, memoryGiB: 8)
        let plan = GuestSetupPlan(id: UUID(), bootID: nil, steps: [.init(id: .administrator, status: .pending)])
        let next = VMSetupGuidance.next(for: plan, boot: nil, record: oldGuest, canRetry: true)
        #expect(next?.step == .administrator)
        #expect(next?.title == "Confirm Administrator Setup")
    }

    @Test func queueGuidanceShowsTheCurrentJob() {
        let boot = VMBoot(id: UUID(), networkConnected: true)
        let plan = GuestSetupPlan(
            id: UUID(), bootID: boot.id,
            steps: [.init(id: .software, status: .installing, detail: "Command Line Tools")])
        let next = VMSetupGuidance.next(for: plan, boot: boot, record: record, canRetry: false)
        #expect(next?.step == .software && next?.detail == "Command Line Tools")
    }

    @Test func runningPlanShowsUnattendedUseBeforeRestart() {
        let boot = VMBoot(id: UUID(), networkConnected: false)
        let plan = GuestSetupPlan(id: UUID(), bootID: boot.id, steps: [], restart: .init(), unattendedUse: .pending)
        let next = VMSetupGuidance.next(for: plan, boot: boot, record: record, canRetry: false)
        #expect(next?.step == .unattendedUse)
    }

    @Test func completedSetupHasNoNextAction() {
        let plan = GuestSetupPlan(id: UUID(), bootID: nil, steps: [.init(id: .restore, status: .complete)])
        #expect(VMSetupGuidance.next(for: plan, boot: nil, record: record, canRetry: true) == nil)
    }
}
