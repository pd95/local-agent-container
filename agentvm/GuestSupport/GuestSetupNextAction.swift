import Foundation

extension GuestSetupPlan {
    enum NextAction: Equatable {
        case installing(Step)
        case reconnect, approveInstallation, openXcode, additionalFiles
        case retryInManager, waitingForInstallation, waitingForFiles, finishingGuestSetup
        case restart, verifyingRestart
        case returnToSetupAccount
    }

    func nextAction(
        connected: Bool, additionalFilesAvailable: Bool, adHocInstallInProgress: Bool,
        guestBoot: UUID? = nil, consoleUser: UInt32? = nil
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
        if setupStepsComplete, let restart {
            if let expected = restart.baselineConsoleUser, let consoleUser, expected != consoleUser {
                return .returnToSetupAccount
            }
            return restart.baselineGuestBoot.map { $0 == guestBoot } == true ? .restart : .verifyingRestart
        }
        let toolWaiting = GuestDeveloperTool.installationOrder.map(Step.init).contains {
            self[$0]?.status == .waitingForGuest || self[$0]?.status == .pending
        }
        if toolWaiting {
            return .waitingForInstallation
        }
        return filesPending ? .waitingForFiles : .finishingGuestSetup
    }
}
