struct VMSetupGuidance: Equatable {
    let title: String
    var detail: String? = nil
    var step: GuestSetupPlan.Step? = nil

    static func next(
        for plan: GuestSetupPlan, boot: VMBoot?, record: VMRecord, canRetry: Bool, needsGuestUpdate: Bool = false
    ) -> Self? {
        guard !plan.isComplete else { return nil }
        let paused = plan.steps.first { $0.status == .paused }
        if paused?.id == .software {
            return .init(
                title: "Review the Installation Queue", detail: paused?.detail, step: .software)
        }
        let needsManualAdministrator = record.guestAccount == nil && plan[.administrator]?.status == .pending
        guard let boot else {
            if let paused {
                return .init(title: canRetry ? "Retry Setup" : "Setup Needs Attention", step: paused.id)
            }
            if needsManualAdministrator, !record.supportsAgentVMGuest {
                return .init(
                    title: "Confirm Administrator Setup",
                    detail: "If you finished macOS Setup Assistant, mark the administrator done. "
                        + "Otherwise, start the VM to finish setup.", step: .administrator)
            }
            let detail = plan.requiredNetworkOnNextStart.map { connected in
                connected ? "Start with networking connected." : "Start with networking disconnected."
            }
            return .init(title: "Start the VM to Continue Setup", detail: detail)
        }
        if let step = plan.steps.first(where: { $0.status == .approval }) {
            return .init(
                title: "Approve Developer Tools Installation",
                detail: "Approve the administrator prompt in the VM.", step: step.id)
        }
        if let step = plan.steps.first(where: { $0.status == .installing }) {
            return installation(for: step.id, online: plan.onlineTools)
        }
        if needsManualAdministrator {
            return .init(
                title: "Set Up the Administrator",
                detail: "Finish macOS Setup Assistant to create an administrator.", step: .administrator)
        }
        if plan[.guest]?.status == .pending, record.guestAccount?.installGuestAutomatically != true {
            return .init(
                title: "Connect AgentVM-Guest",
                detail: "In Finder, open AgentVM-Guest from My Shared Files → AgentVM Setup. "
                    + "Choose Install & Connect with Open at Login enabled.", step: .guest)
        }
        if plan[.xcode]?.status == .firstLaunch {
            return .init(
                title: "Finish Xcode Setup", detail: "Open Xcode in the VM and follow its first-launch prompts.",
                step: .xcode)
        }
        if plan.requiresXcodeSetup == true, plan[.xcode]?.status == .waitingForGuest,
            let report = boot.liveGuestBuild(), report.supportsXcodeSetup != true
        {
            return .init(
                title: "Update Guest to Continue Installing Xcode",
                detail: "The other tools in this installation will wait for Guest to update.", step: .xcode)
        }
        let waiting = plan.steps.first { $0.status == .waitingForGuest }
        if needsGuestUpdate, let waiting {
            return .init(
                title: "Waiting for AgentVM-Guest", detail: VMDeveloperToolsStatus.updateGuestHint, step: waiting.id)
        }
        if plan[.additionalFiles]?.status == .pending, plan.additionalFilesMounted {
            return .init(
                title: "Use Additional Files",
                detail: "In Finder, open My Shared Files → AgentVM Installers → Additional Files.",
                step: .additionalFiles)
        }
        if let paused {
            return .init(title: "Shut Down the VM to Retry Setup", step: paused.id)
        }
        if let online = plan.requiredNetworkOnNextStart, boot.networkConnected != online {
            return .init(
                title: "Continue Setup on the Next Start",
                detail: online ? "Shut down and start connected." : "Shut down and start disconnected.")
        }
        if plan.setupStepsComplete, plan.unattendedUse == .pending {
            return .init(
                title: "Review Unattended Use",
                detail: "Open AgentVM-Guest to check automatic login and the Lock Screen password, "
                    + "or keep the current settings.", step: .unattendedUse)
        }
        if let restart = plan.restart, plan.setupStepsComplete, !restart.verified {
            if restart.baselineGuestBoot == nil {
                return .init(
                    title: "Verify the Guest Connection", detail: VMDeveloperToolsStatus.updateGuestHint,
                    step: .restart)
            }
            return .init(
                title: "Restart to Finish Setup",
                detail: "Restart the VM and let AgentVM-Guest reconnect. Sign in or open Guest if needed.",
                step: .restart)
        }
        if let waiting {
            return .init(title: "Waiting for AgentVM-Guest", step: waiting.id)
        }
        return nil
    }

    private static func installation(
        for step: GuestSetupPlan.Step, online: Set<GuestDeveloperTool>?
    ) -> Self {
        if step == .commandLineTools, online?.contains(.commandLineTools) == true {
            return .init(
                title: "Finish Command Line Tools Installation",
                detail: "Follow the macOS installer in the VM.", step: step)
        }
        if step == .homebrew, online?.contains(.homebrew) == true {
            return .init(
                title: "Installing or Updating Homebrew",
                detail: "Follow any prompts in guest Terminal.", step: step)
        }
        return .init(title: step.installationProgress, step: step)
    }
}
