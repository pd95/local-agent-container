import Foundation

struct VMRefreshRun {
    var progress: VMRefreshProgress
    let bootID: UUID

    private var handledFinalizeIDs: Set<UUID> = []
    private(set) var handledFinalizeID: UUID?
    private(set) var finalizingSession: GuestShutdown.Session?
    private var shutdownEvidence: GuestSetupPlan.RestartEvidence?
    private var shutdownDeadline: ContinuousClock.Instant?
    var finalizing: Bool { shutdownEvidence != nil }

    init(progress: VMRefreshProgress, bootID: UUID) {
        self.progress = progress
        self.bootID = bootID
    }

    func snapshot(shutdown: VMBoot.Shutdown?) -> GuestSetupPlan {
        let requested = finalizing && shutdown == .waiting
        let shutdownStatus: GuestRefreshPlan.Shutdown? =
            handledFinalizeID == nil ? nil : (requested ? .requested : .tryAgain)
        let refresh = GuestRefreshPlan(
            restart: progress.restart.snapshot, verifiedGuest: progress.verifiedGuest, tools: toolStatus,
            shutdown: shutdownStatus, handledFinalizeID: handledFinalizeID)
        return .init(id: progress.generation, bootID: bootID, steps: [], refresh: refresh)
    }

    @discardableResult
    mutating func receive(
        _ evidence: GuestSetupPlan.RestartEvidence, action: GuestRefreshPlan.Action? = nil,
        canRequestShutdown: Bool = true
    ) -> Bool {
        if let action, action.kind == .finalize {
            // Finalize must use the already advertised kernel identity. Its frame cannot establish a new one.
            return canRequestShutdown && consumeFinalize(action, evidence: evidence)
        }
        observe(evidence)
        return false
    }

    private mutating func observe(_ evidence: GuestSetupPlan.RestartEvidence) {
        if let shutdownEvidence, shutdownEvidence != evidence {
            cancelFinalization()
        }
        guard toolStatus == nil, progress.pendingXcode == nil else { return }
        progress.observeRestart(evidence)
    }

    private mutating func consumeFinalize(
        _ action: GuestRefreshPlan.Action, evidence: GuestSetupPlan.RestartEvidence
    ) -> Bool {
        guard matches(action, kind: .finalize), toolStatus == nil, progress.pendingXcode == nil,
            action.guest == evidence, progress.verifiedGuest == evidence,
            action.session.map({ matches($0, evidence: evidence) }) ?? true,
            handledFinalizeIDs.insert(action.id).inserted
        else { return false }
        handledFinalizeID = action.id
        // Older Guests can finalize through the native request, but cannot authorize a desktop action.
        finalizingSession = action.session
        shutdownEvidence = evidence
        shutdownDeadline = nil
        return true
    }

    private func matches(_ session: GuestShutdown.Session, evidence: GuestSetupPlan.RestartEvidence) -> Bool {
        session.guestBoot == evidence.guestBoot && session.user == evidence.consoleUser
    }

    func matchesFinalizingSession(_ session: GuestShutdown.Session) -> Bool {
        finalizingSession == session
    }

    mutating func cancelFinalization() {
        finalizingSession = nil
        shutdownEvidence = nil
        shutdownDeadline = nil
    }

    mutating func trackShutdown(until deadline: ContinuousClock.Instant) {
        guard finalizing else { return }
        shutdownDeadline = deadline
    }

    func canFinalizeCleanStop(at now: ContinuousClock.Instant = .now) -> Bool {
        guard let shutdownEvidence, let shutdownDeadline, now < shutdownDeadline else { return false }
        return progress.verifiedGuest == shutdownEvidence
    }

    private func matches(_ action: GuestRefreshPlan.Action, kind: GuestRefreshPlan.Action.Kind) -> Bool {
        action.kind == kind && action.planID == progress.generation && action.bootID == bootID
    }

    private var toolStatus: GuestRefreshPlan.ToolStatus? {
        if progress.softwarePending == true { return .needsAttention }
        return progress.unresolvedTools.isEmpty ? nil : .needsAttention
    }
}
