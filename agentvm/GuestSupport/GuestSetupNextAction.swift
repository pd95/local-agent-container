extension GuestSetupPlan {
    enum NextAction: Equatable {
        case installing(Step)
        case reconnect, approveInstallation, openXcode, additionalFiles
        case retryInManager, waitingForInstallation, waitingForFiles, finishingGuestSetup
    }

    func nextAction(
        connected: Bool, additionalFilesAvailable: Bool, adHocInstallInProgress: Bool
    ) -> NextAction? {
        guard !isComplete else { return nil }
        guard connected else { return .reconnect }
        if adHocInstallInProgress { return nil }
        if steps.contains(where: { $0.status == .approval }) { return .approveInstallation }
        if let step = steps.first(where: { $0.status == .installing }) { return .installing(step.id) }
        if self[.xcode]?.status == .firstLaunch { return .openXcode }
        let filesPending = self[.additionalFiles]?.status == .pending
        if filesPending && additionalFilesMounted && additionalFilesAvailable { return .additionalFiles }
        if steps.contains(where: { $0.status == .paused }) { return .retryInManager }
        let toolWaiting = [Step.commandLineTools, .xcode].contains {
            self[$0]?.status == .waitingForGuest || self[$0]?.status == .pending
        }
        if toolWaiting {
            return .waitingForInstallation
        }
        return filesPending ? .waitingForFiles : .finishingGuestSetup
    }
}
