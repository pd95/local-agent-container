import SwiftUI

struct VMDeveloperToolsStatus: View {
    enum Presentation {
        case guest
        case manager(currentBoot: UUID?)
    }

    static let updateGuestHint = "To update AgentVM-Guest, open it from My Shared Files → AgentVM Setup."

    let report: GuestDeveloperToolsReport
    let hasGuestConnection: Bool
    var presentation: Presentation = .guest

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Developer Tools Setup").font(.headline).accessibilityAddTraits(.isHeader)
            switch presentation {
            case .guest:
                Text(phaseLabel).foregroundStyle(.secondary)
            case .manager(let currentBoot):
                managerPhase(currentBoot: currentBoot)
            }
            if let message = report.message { Text(message).foregroundStyle(.secondary) }
            ForEach(report.results, id: \.tool) { result in
                switch presentation {
                case .guest:
                    LabeledContent(result.tool.title, value: summary(result))
                case .manager(let currentBoot):
                    managerRow(result, isCurrent: currentBoot == report.jobID)
                }
            }
        }
    }

    private func managerPhase(currentBoot: UUID?) -> some View {
        let isCurrent = currentBoot == report.jobID
        let label: String
        if needsXcodeFirstLaunch {
            label = "Xcode needs first launch."
        } else if !report.phase.isFinished, !isCurrent {
            label = "The last installation ended before AgentVM verified all tools."
        } else {
            label = phaseLabel
        }
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            phaseMarker(isCurrent: isCurrent)
            Text(label)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var needsXcodeFirstLaunch: Bool {
        report.phase == .complete && report.results.contains { $0.tool == .xcode && $0.needsFirstLaunch == true }
    }

    private func phaseMarker(isCurrent: Bool) -> SetupStatusMarker {
        switch report.phase {
        case .complete where needsXcodeFirstLaunch: .attention
        case .complete: .complete
        case .approval where isCurrent: .next
        case .installing where isCurrent: .working
        case .waitingForGuest where isCurrent: .pending
        default: .attention
        }
    }

    private func managerRow(_ result: GuestDeveloperToolsReport.Result, isCurrent: Bool) -> some View {
        let awaitingVerification = !report.phase.isFinished && isCurrent && result.failure == nil
        let verificationLost =
            !report.phase.isFinished && !isCurrent
            || report.phase == .interrupted && report.hasVerifiedResults != true
            || report.phase == .failed && report.message != nil
        let action = result.needsFirstLaunch == true ? "Open Xcode to finish setup." : nil
        let detail: String?
        if awaitingVerification {
            detail = "Awaiting verification."
        } else if verificationLost, result.failure == nil {
            detail = "Installation could not be verified."
        } else {
            detail = result.failure ?? action
        }
        let value = result.failure == nil ? release(result) : "Needs attention"
        let marker: SetupStatusMarker = awaitingVerification ? .pending : (detail == nil ? .complete : .attention)
        let status = awaitingVerification ? "Awaiting verification" : (detail == nil ? "Done" : "Needs attention")
        let spokenValue = result.failure == nil ? "\(status), \(value)" : nil
        return SetupStatusRow(
            marker: marker, title: result.tool.title, value: value, spokenValue: spokenValue, detail: detail)
    }

    private var phaseLabel: String {
        switch report.phase {
        case .waitingForGuest:
            hasGuestConnection
                ? "Waiting for AgentVM-Guest. \(Self.updateGuestHint)"
                : "Waiting for AgentVM-Guest…"
        case .approval: "Approve the administrator prompt in the guest to continue."
        case .installing:
            if report.currentToolIsOnline == true, report.currentTool == .commandLineTools {
                "Follow the macOS Command Line Tools installer in the VM."
            } else if report.currentToolIsOnline == true, report.currentTool == .homebrew {
                "Installing or updating Homebrew. Follow any prompts in guest Terminal."
            } else {
                report.currentTool.map { "Installing \($0.title)…" } ?? "Installing…"
            }
        case .complete: "Installation finished."
        case .cancelled: "Administrator approval was cancelled."
        case .failed: "Setup needs attention."
        case .interrupted: "Setup was interrupted. Check the installed tools in the guest before trying again."
        }
    }

    private func summary(_ result: GuestDeveloperToolsReport.Result) -> String {
        if let failure = result.failure { return failure }
        let version = release(result)
        return result.needsFirstLaunch == true ? "\(version) · Open Xcode to finish setup" : version
    }

    private func release(_ result: GuestDeveloperToolsReport.Result) -> String {
        let version = result.version ?? "Installed"
        return result.build.map { "\(version) (\($0))" } ?? version
    }
}
