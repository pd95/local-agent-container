import SwiftUI

struct GuestSetupChecklist: View {
    enum Presentation {
        case manager(next: GuestSetupPlan.Step?, isRunning: Bool)
        case guided(GuestSetupPlan.NextAction?)
    }

    let plan: GuestSetupPlan
    let presentation: Presentation

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if case .guided = presentation {
                Text(plan.refresh != nil ? "Refresh" : (plan.isComplete ? "Setup complete" : "Setup Plan"))
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
            }
            ForEach(plan.checklist) { step in
                switch presentation {
                case .manager(let next, let isRunning):
                    managerRow(step, isNext: step.id == next, isRunning: isRunning)
                case .guided:
                    guidedRow(step, isNext: step.id == nextStep)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var nextStep: GuestSetupPlan.Step? {
        switch presentation {
        case .guided(.approveInstallation): plan.steps.first { $0.status == .approval }?.id
        case .guided(.openXcode): .xcode
        case .guided(.finishOnlineCLT): .commandLineTools
        case .guided(.finishOnlineHomebrew): .homebrew
        case .guided(.additionalFiles): .additionalFiles
        case .guided(.unattendedUse): .unattendedUse
        case .guided(.restart): .restart
        case .guided(.finalizeRefresh), .guided(.shuttingDownRefresh): .finalizeRefresh
        default: nil
        }
    }

    private func guidedRow(_ step: GuestSetupPlan.Entry, isNext: Bool) -> some View {
        let status = guidedStatus(step.status, isNext: isNext)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                isNext ? SetupStatusMarker.next : marker(for: step.status, isNext: false)
                LabeledContent {
                    Text(status).foregroundStyle(.secondary)
                } label: {
                    Text(step.id.title).fontWeight(isNext ? .semibold : .regular)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(step.id.title)
            .accessibilityValue(status)
            detail(for: step).padding(.leading, 24)
        }
    }

    private func managerRow(_ step: GuestSetupPlan.Entry, isNext: Bool, isRunning: Bool) -> some View {
        let status =
            !isRunning && step.status == .installing
            ? "Waiting to resume" : guidedStatus(step.status, isNext: isNext)
        let release = step.version.map { version in step.build.map { "\(version) (\($0))" } ?? version }
        return SetupStatusRow(
            marker: !isRunning && step.status == .installing ? .pending : marker(for: step.status, isNext: isNext),
            title: step.id.title, value: release ?? status,
            spokenValue: release.map { "\(status), \($0)" },
            detail: step.status == .firstLaunch && release != nil ? step.status.title : step.detail)
    }

    private func marker(for status: GuestSetupPlan.Status, isNext: Bool) -> SetupStatusMarker {
        switch status {
        case .complete: .complete
        case .paused: .attention
        case .installing: .working
        default: isNext ? .next : .pending
        }
    }

    private func guidedStatus(_ status: GuestSetupPlan.Status, isNext: Bool) -> String {
        switch status {
        case .pending where isNext: "Next"
        case .approval: isNext ? "Needs approval" : "Waiting for approval"
        case .firstLaunch: "First launch required"
        case .waitingForGuest: "Waiting to start"
        default: status.title
        }
    }

    @ViewBuilder
    private func detail(for step: GuestSetupPlan.Entry) -> some View {
        if let detail = step.detail {
            Text(detail).font(.callout).foregroundStyle(.secondary)
        }
    }
}
