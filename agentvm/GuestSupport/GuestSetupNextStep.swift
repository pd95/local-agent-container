import SwiftUI

struct GuestSetupNextStep: View {
    let action: GuestSetupPlan.NextAction
    let confirmingFiles: Bool
    let openXcode: () -> Void
    let openFiles: () -> Void
    let markFilesDone: () -> Void
    let requestingRestart: Bool
    let opensAtLogin: Bool
    let restart: () -> Void
    let later: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch action {
            case .reconnect:
                ProgressView("Waiting for AgentVM to reconnect…")
            case .approveInstallation:
                Text("Approve Developer Tools Installation").font(.headline)
                Text("Approve the macOS administrator prompt when it appears.")
            case .installing(let step):
                ProgressView(step.installationProgress)
            case .finishOnlineCLT:
                Text("Finish Command Line Tools Installation").font(.headline)
                Text("In the macOS installer, click Install and follow the prompts. Keep the VM running.")
                ProgressView("Waiting for the macOS installer…")
            case .finishOnlineHomebrew:
                Text("Homebrew Setup").font(.headline)
                Text("If Terminal asks for approval, follow its instructions inside the VM.")
                ProgressView("Installing or updating Homebrew…")
            case .startWithNetwork(let online):
                Text("Continue on the Next Start").font(.headline)
                let network = online ? "connected" : "disconnected"
                Text("Shut down and start with networking \(network) in Manager.")
            case .openXcode:
                Text("Finish Xcode Setup").font(.headline)
                Text("Open Xcode and follow its first-launch prompts.")
                Button("Open Xcode", action: openXcode).buttonStyle(.borderedProminent)
            case .additionalFiles:
                Text("Additional Files").font(.headline)
                Text("Open the shared files in Finder. Mark this step done when you finish.")
                HStack {
                    Button("Open Additional Files", systemImage: "folder", action: openFiles)
                        .buttonStyle(.borderedProminent)
                    Button("Mark Files Done", action: markFilesDone).disabled(confirmingFiles)
                }
            case .retryInManager:
                Text("Setup Needs Attention").font(.headline)
                Text("Open this VM in AgentVM Manager to review the issue and retry setup.")
            case .waitingForInstallation:
                ProgressView("Waiting for Developer Tools installation…")
            case .waitingForFiles:
                ProgressView("Waiting for Additional Files…")
            case .finishingGuestSetup:
                ProgressView("Finishing Guest setup…")
            case .restart:
                Text("Restart to Finish Setup").font(.headline)
                Text("Restart the VM to confirm AgentVM-Guest reconnects.")
                Text("You can adjust Finder, the Dock, and System Settings before restarting.")
                    .foregroundStyle(.secondary)
                if !opensAtLogin {
                    Text("After restarting, sign in and open AgentVM-Guest to finish setup.")
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Button("Restart VM", action: restart).buttonStyle(.borderedProminent)
                    Button("Later", action: later)
                }
                .disabled(requestingRestart)
            case .verifyingRestart:
                ProgressView("Waiting for AgentVM to confirm the guest boot…")
            case .returnToSetupAccount:
                Text("Sign In to the Setup Account").font(.headline)
                Text("Sign in to the macOS account that finished setup, then open AgentVM-Guest if needed.")
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}
