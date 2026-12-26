import Foundation

extension GuestSetupPlan {
    enum NextAction: Equatable {
        case reconnect, additionalFiles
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
        let filesPending = self[.additionalFiles]?.status == .pending
        if filesPending && additionalFilesMounted && additionalFilesAvailable { return .additionalFiles }
        if steps.contains(where: { $0.status == .paused }) { return .retryInManager }
        if setupStepsComplete {
            if let expected = restart?.baselineConsoleUser, let consoleUser, expected != consoleUser {
                return .returnToSetupAccount
            }
            if unattendedUse == .pending { return .unattendedUse }
            if let restart {
                return restart.baselineGuestBoot.map { $0 == guestBoot } == true ? .restart : .verifyingRestart
            }
        }
        if let software = self[.software], software.status != .complete {
            return .waitingForInstallation
        }
        return filesPending ? .waitingForFiles : .finishingGuestSetup
    }
}
