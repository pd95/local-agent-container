import Foundation
import Testing

@testable import AgentVM

struct VMSetupGuidanceTests {
    private let record = VMRecord(
        id: UUID(), name: "Setup guidance", release: "27.3", build: "26C62", diskGiB: 64, cpuCount: 4, memoryGiB: 8)

    @Test func stoppedPlanShowsHowToStartOrRetry() {
        let pending = GuestSetupPlan(
            id: UUID(), bootID: nil, steps: [.init(id: .homebrew, status: .pending)], requiredNetworkOnNextStart: true)
        let next = VMSetupGuidance.next(for: pending, boot: nil, record: record, canRetry: true)
        #expect(next?.detail == "Start with networking connected.")

        let paused = GuestSetupPlan(
            id: UUID(), bootID: nil, steps: [.init(id: .homebrew, status: .paused)], requiredNetworkOnNextStart: true)
        let retry = VMSetupGuidance.next(for: paused, boot: nil, record: record, canRetry: true)
        #expect(retry?.title == "Retry Setup")
        #expect(retry?.step == .homebrew)
    }

    @Test func mountedFilesCanBeCompletedBeforeARequiredShutdown() {
        let boot = VMBoot(id: UUID(), networkConnected: false)
        let steps: [GuestSetupPlan.Entry] = [
            .init(id: .homebrew, status: .paused), .init(id: .additionalFiles, status: .pending),
        ]
        let plan = GuestSetupPlan(
            id: UUID(), bootID: boot.id, steps: steps, additionalFilesMounted: true, requiredNetworkOnNextStart: true)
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

    @Test func activeOnlineInstallerTakesPrecedenceOverOtherPendingWork() {
        let boot = VMBoot(id: UUID(), networkConnected: true)
        let steps: [GuestSetupPlan.Entry] = [
            .init(id: .commandLineTools, status: .installing), .init(id: .additionalFiles, status: .pending),
        ]
        let plan = GuestSetupPlan(
            id: UUID(), bootID: boot.id, steps: steps, additionalFilesMounted: true, onlineTools: [.commandLineTools])
        let next = VMSetupGuidance.next(for: plan, boot: boot, record: record, canRetry: false)
        #expect(next?.step == .commandLineTools)
        #expect(next?.detail == "Follow the macOS installer in the VM.")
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
