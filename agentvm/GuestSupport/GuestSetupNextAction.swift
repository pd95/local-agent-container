import Foundation

extension GuestSetupPlan {
    enum NextAction: Equatable {
        case installing(Step)
        case finishOnlineCLT
        case finishOnlineHomebrew
        case startWithNetwork(Bool)
        case reconnect, approveInstallation, openXcode, additionalFiles
        case retryInManager, waitingForInstallation, waitingForFiles, finishingGuestSetup
        case unattendedUse, restart, verifyingRestart
        case returnToSetupAccount
        case refreshToolsNeedAttention, finalizeRefresh, shuttingDownRefresh
    }

    func nextAction(
        connected: Bool, additionalFilesAvailable: Bool, adHocInstallInProgress: Bool,
        guestBoot: UUID? = nil, consoleUser: UInt32? = nil
    ) -> NextAction? {
        if let refresh {
            guard connected else { return .reconnect }
            if refresh.tools == .working { return adHocInstallInProgress ? nil : .waitingForInstallation }
            if refresh.xcode != nil { return .openXcode }
            if refresh.tools == .needsAttention { return .refreshToolsNeedAttention }
            if let expected = refresh.restart.baselineConsoleUser, let consoleUser, expected != consoleUser {
                return .returnToSetupAccount
            }
            if refresh.shutdown == .requested { return .shuttingDownRefresh }
            guard let guestBoot, consoleUser != nil, let baseline = refresh.restart.baselineGuestBoot else {
                return .verifyingRestart
            }
            if let verified = refresh.verifiedGuest, verified.guestBoot == guestBoot,
                verified.consoleUser == consoleUser
            {
                return .finalizeRefresh
            }
            return !refresh.restart.verified && guestBoot == baseline ? .restart : .verifyingRestart
        }
        guard !isComplete else { return nil }
        guard connected else { return .reconnect }
        if adHocInstallInProgress { return nil }
        if steps.contains(where: { $0.status == .approval }) { return .approveInstallation }
        if let step = steps.first(where: { $0.status == .installing }) {
            if step.id == .commandLineTools, onlineTools?.contains(.commandLineTools) == true {
                return .finishOnlineCLT
            }
            if step.id == .homebrew, onlineTools?.contains(.homebrew) == true { return .finishOnlineHomebrew }
            return .installing(step.id)
        }
        if self[.xcode]?.status == .firstLaunch { return .openXcode }
        let filesPending = self[.additionalFiles]?.status == .pending
        if filesPending && additionalFilesMounted && additionalFilesAvailable { return .additionalFiles }
        if steps.contains(where: { $0.status == .paused }) { return .retryInManager }
        if let requiredNetworkOnNextStart { return .startWithNetwork(requiredNetworkOnNextStart) }
        if setupStepsComplete {
            if let expected = restart?.baselineConsoleUser, let consoleUser, expected != consoleUser {
                return .returnToSetupAccount
            }
            if unattendedUse == .pending { return .unattendedUse }
            if let restart {
                return restart.baselineGuestBoot.map { $0 == guestBoot } == true ? .restart : .verifyingRestart
            }
        }
        let toolWaiting = GuestDeveloperTool.installationOrder.map(Step.init).contains {
            self[$0]?.status == .waitingForGuest || self[$0]?.status == .pending
        }
        if toolWaiting || self[.software]?.status == .waitingForGuest {
            return .waitingForInstallation
        }
        return filesPending ? .waitingForFiles : .finishingGuestSetup
    }
}
