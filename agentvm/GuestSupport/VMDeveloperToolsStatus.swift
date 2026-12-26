import SwiftUI

struct VMDeveloperToolsStatus: View {
    enum Audience: Equatable {
        case guest
        case manager
    }

    static let updateGuestHint = "To update AgentVM-Guest, open it from My Shared Files → AgentVM Setup."

    let report: GuestDeveloperToolsReport
    let hasGuestConnection: Bool
    let isCurrent: Bool
    let audience: Audience
    var isExpanded: Binding<Bool>?

    var body: some View {
        let canCollapse =
            report.phase == .complete && report.message == nil && !report.results.isEmpty
            && report.results.allSatisfy { $0.version != nil && $0.failure == nil && $0.needsFirstLaunch != true }
        VMStatusSection(
            title: "Developer Tools Setup", status: status,
            marker: phaseMarker, isExpanded: canCollapse ? isExpanded : nil
        ) {
            if let detail = phaseDetail {
                Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let message = report.message { Text(message).foregroundStyle(.secondary) }
            ForEach(report.results, id: \.tool) { result in
                resultRow(result)
            }
        }
    }

    private var status: String {
        if !report.phase.isFinished, !isCurrent { return "Unverified" }
        switch report.phase {
        case .waitingForGuest: return "Waiting for Guest"
        case .approval: return "Needs approval"
        case .installing:
            return report.xcodeStep?.title ?? report.currentTool.map { "Installing \($0.title)…" } ?? "Installing…"
        case .complete: return needsXcodeFirstLaunch ? "Xcode needs first launch" : "Installation finished"
        case .cancelled: return "Approval cancelled"
        case .failed: return "Needs attention"
        case .interrupted: return "Interrupted"
        }
    }

    private var phaseDetail: String? {
        if !report.phase.isFinished, !isCurrent {
            return "The last installation ended before AgentVM verified all tools."
        }
        switch report.phase {
        case .waitingForGuest where hasGuestConnection && audience == .manager: return Self.updateGuestHint
        case .approval:
            return audience == .guest
                ? "Approve the macOS administrator prompt when it appears."
                : "Approve the administrator prompt in the guest to continue."
        case .interrupted:
            return audience == .guest
                ? "Check the installed tools before trying again."
                : "Check the installed tools in the guest before trying again."
        case .installing where report.currentToolIsOnline == true:
            switch report.currentTool {
            case .commandLineTools:
                return audience == .guest ? "Follow the macOS installer." : "Follow the macOS installer in the VM."
            case .homebrew:
                return audience == .guest ? "Follow any prompts in Terminal." : "Follow any prompts in guest Terminal."
            default: return nil
            }
        default: return nil
        }
    }

    private var needsXcodeFirstLaunch: Bool {
        report.phase == .complete && report.results.contains { $0.tool == .xcode && $0.needsFirstLaunch == true }
    }

    private var phaseMarker: SetupStatusMarker {
        switch report.phase {
        case .complete where needsXcodeFirstLaunch: .attention
        case .complete: .complete
        case .approval where isCurrent: .next
        case .installing where isCurrent: .working
        case .waitingForGuest where isCurrent: .pending
        default: .attention
        }
    }

    private func resultRow(_ result: GuestDeveloperToolsReport.Result) -> some View {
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
        let value = result.failure == nil || result.xcodeBuild != nil ? release(result) : "Needs attention"
        let marker: SetupStatusMarker = awaitingVerification ? .pending : (detail == nil ? .complete : .attention)
        let status = awaitingVerification ? "Awaiting verification" : (detail == nil ? "Done" : "Needs attention")
        let spokenValue = result.failure == nil ? "\(status), \(value)" : nil
        return SetupStatusRow(
            marker: marker, title: result.tool.title, value: value, spokenValue: spokenValue, detail: detail)
    }

    private func release(_ result: GuestDeveloperToolsReport.Result) -> String {
        let version = result.version ?? "Installed"
        return result.build.map { "\(version) (\($0))" } ?? version
    }
}
