struct VMSetupGuidance: Equatable {
    let title: String
    var detail: String? = nil
    var step: GuestSetupPlan.Step? = nil

    static func next(
        for plan: GuestSetupPlan, boot: VMBoot?, record: VMRecord, canRetry: Bool
    ) -> Self? {
        guard !plan.isComplete else { return nil }
        let paused = plan.steps.first { $0.status == .paused }
        if paused?.id == .software {
            return .init(
                title: "Review the Installation Queue", detail: paused?.detail, step: .software)
        }
        let needsManualAdministrator = record.guestAccount == nil && plan[.administrator]?.status == .pending
        guard boot != nil else {
            if let paused {
                return .init(title: canRetry ? "Retry Setup" : "Setup Needs Attention", step: paused.id)
            }
            if needsManualAdministrator, !record.supportsAgentVMGuest {
                return .init(
                    title: "Confirm Administrator Setup",
                    detail: "If you finished macOS Setup Assistant, mark the administrator done. "
                        + "Otherwise, start the VM to finish setup.", step: .administrator)
            }
            return .init(title: "Start the VM to Continue Setup")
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
        if plan[.additionalFiles]?.status == .pending, plan.additionalFilesMounted {
            return .init(
                title: "Use Additional Files",
                detail: "In Finder, open My Shared Files → AgentVM Installers → Additional Files.",
                step: .additionalFiles)
        }
        if let paused {
            return .init(title: "Shut Down the VM to Retry Setup", step: paused.id)
        }
        if let software = plan[.software], software.status != .complete {
            return .init(title: "Installation Queue", detail: software.detail, step: .software)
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
                    title: "Verify the Guest Connection", detail: "Open AgentVM-Guest from AgentVM Setup in Finder.",
                    step: .restart)
            }
            return .init(
                title: "Restart to Finish Setup",
                detail: "Restart the VM and let AgentVM-Guest reconnect. Sign in or open Guest if needed.",
                step: .restart)
        }
        return nil
    }
}
