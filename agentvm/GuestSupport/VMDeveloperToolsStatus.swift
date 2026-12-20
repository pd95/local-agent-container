import SwiftUI

struct VMDeveloperToolsStatus: View {
    static let updateGuestHint = "To update AgentVM-Guest, open it from My Shared Files → AgentVM Setup."

    let report: GuestDeveloperToolsReport
    let hasGuestConnection: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Developer Tools Setup").font(.headline)
            Text(phaseLabel).foregroundStyle(.secondary)
            if let message = report.message { Text(message).foregroundStyle(.secondary) }
            ForEach(report.results, id: \.tool) { result in
                LabeledContent(result.tool.title, value: summary(result))
            }
        }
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
        let version = result.version ?? "Installed"
        let release = result.build.map { "\(version) (\($0))" } ?? version
        return result.needsFirstLaunch == true ? "\(release) · Open Xcode to finish setup" : release
    }
}
