import Foundation

struct VMRefreshRun {
    var progress: VMRefreshProgress
    let bootID: UUID

    private var handledFinalizeIDs: Set<UUID> = []
    private(set) var handledFinalizeID: UUID?
    private var shutdownEvidence: GuestSetupPlan.RestartEvidence?
    private var shutdownDeadline: ContinuousClock.Instant?

    init(progress: VMRefreshProgress, bootID: UUID) {
        self.progress = progress
        self.bootID = bootID
    }

    func snapshot(shutdown: VMBoot.Shutdown?) -> GuestSetupPlan {
        let requested = shutdownDeadline.map { ContinuousClock.now < $0 } == true && shutdown == .waiting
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
            self.shutdownEvidence = nil
            shutdownDeadline = nil
        }
        guard toolStatus == nil, progress.pendingXcode == nil else { return }
        progress.observeRestart(evidence)
    }

    private mutating func consumeFinalize(
        _ action: GuestRefreshPlan.Action, evidence: GuestSetupPlan.RestartEvidence
    ) -> Bool {
        guard matches(action, kind: .finalize), toolStatus == nil, progress.pendingXcode == nil,
            action.guest == evidence, progress.verifiedGuest == evidence, handledFinalizeIDs.insert(action.id).inserted
        else { return false }
        handledFinalizeID = action.id
        shutdownEvidence = nil
        shutdownDeadline = nil
        return true
    }

    mutating func trackShutdown(_ evidence: GuestSetupPlan.RestartEvidence, until deadline: ContinuousClock.Instant) {
        shutdownEvidence = evidence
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
