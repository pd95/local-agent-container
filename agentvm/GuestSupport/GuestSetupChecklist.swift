import SwiftUI

struct GuestSetupChecklist: View {
    enum Presentation {
        case summary
        case guided(GuestSetupPlan.NextAction?)
    }

    let plan: GuestSetupPlan
    var presentation: Presentation = .summary

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(plan.isComplete ? "Setup complete" : "Setup Plan").font(.headline)
            ForEach(plan.checklist) { step in
                switch presentation {
                case .summary:
                    VStack(alignment: .leading, spacing: 3) {
                        LabeledContent(step.id.title, value: step.status.title)
                        detail(for: step)
                    }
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
        case .guided(.restart): .restart
        default: nil
        }
    }

    private func guidedRow(_ step: GuestSetupPlan.Entry, isNext: Bool) -> some View {
        let status = guidedStatus(step.status, isNext: isNext)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                indicator(for: step.status, isNext: isNext)
                    .frame(width: 16)
                    .accessibilityHidden(true)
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

    @ViewBuilder
    private func indicator(for status: GuestSetupPlan.Status, isNext: Bool) -> some View {
        if isNext {
            Image(systemName: "arrow.right.circle.fill").foregroundStyle(Color.accentColor)
        } else {
            switch status {
            case .complete:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            case .paused:
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
            case .installing:
                ProgressView().progressViewStyle(.circular).controlSize(.small)
            default:
                Image(systemName: "circle").foregroundStyle(.secondary)
            }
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
