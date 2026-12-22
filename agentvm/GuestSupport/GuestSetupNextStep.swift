import SwiftUI

struct GuestSetupNextStep: View {
    let action: GuestSetupPlan.NextAction
    let confirmingFiles: Bool
    let openXcode: () -> Void
    let openFiles: () -> Void
    let markFilesDone: () -> Void
    let requestingRestart: Bool
    let opensAtLogin: Bool
    let signsInAutomatically: Bool
    let restart: () -> Void
    let later: () -> Void
    let refresh: GuestRefreshPlan?
    let openSoftwareUpdate: () -> Void
    let sendingFinalize: Bool
    let finalize: () -> Void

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
            case .unattendedUse:
                EmptyView()
            case .restart:
                Text(refresh == nil ? "Restart to Finish Setup" : "Restart to Verify Refresh").font(.headline)
                if refresh == nil {
                    Text("Restart the VM to confirm AgentVM-Guest reconnects.")
                    Text("You can adjust Finder, the Dock, and System Settings before restarting.")
                        .foregroundStyle(.secondary)
                } else {
                    Text("When your changes are ready, restart the VM and check that they work.")
                    Button(
                        GuestSessionSettings.SettingsPane.softwareUpdate.buttonTitle, systemImage: "gear",
                        action: openSoftwareUpdate
                    )
                    .help("System Settings → General → Software Update")
                    .disabled(requestingRestart)
                }
                if let restartLoginHint {
                    Text(restartLoginHint).foregroundStyle(.secondary)
                }
                HStack {
                    Button("Restart VM", action: restart).buttonStyle(.borderedProminent)
                    Button("Later", action: later)
                }
                .disabled(requestingRestart)
            case .verifyingRestart:
                ProgressView("Waiting for AgentVM to confirm the guest boot…")
            case .returnToSetupAccount:
                Text(refresh == nil ? "Sign In to the Setup Account" : "Sign In to the Refresh Account")
                    .font(.headline)
                Text("Sign in to the same macOS account, then open AgentVM-Guest if needed.")
            case .refreshToolsNeedAttention:
                Text("Developer Tools Need Attention").font(.headline)
                Text("Shut down and open Developer Tools in AgentVM Manager to try again.")
            case .finalizeRefresh:
                Text("Refresh Restart Verified").font(.headline)
                Text("Shut down the refresh VM, then choose Save as New Revision in AgentVM Manager.")
                if refresh?.shutdown == .tryAgain {
                    Text("Confirm in macOS if prompted. You can also shut down from the Apple menu.")
                        .foregroundStyle(.secondary)
                }
                Button("Shut Down and Finalize", action: finalize)
                    .buttonStyle(.borderedProminent)
                    .disabled(sendingFinalize)
            case .shuttingDownRefresh:
                ProgressView("Shutting down…")
                Text("Confirm Shut Down in macOS if prompted.")
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var restartLoginHint: String? {
        switch (signsInAutomatically, opensAtLogin) {
        case (true, true): nil
        case (true, false): "After restarting, open AgentVM-Guest."
        case (false, true): "After restarting, sign in to this guest account."
        case (false, false): "After restarting, sign in to this guest account and open AgentVM-Guest."
        }
    }
}
