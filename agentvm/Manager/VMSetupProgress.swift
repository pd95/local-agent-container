import Foundation

struct VMSetupProgress: Codable, Equatable, Sendable {
    static let filename = "setup-progress.json"

    let id: UUID
    var additionalFilesBootID: UUID?
    var replacementMedia: VMSetupPlan?
    var restart: VMSetupRestart?
    private(set) var unattendedUse: GuestSetupPlan.UnattendedUse?
    private var hasUnattendedGuestSupport: Bool?
    private var unattendedConsoleUser: UInt32?
    var steps: [GuestSetupPlan.Step: GuestSetupPlan.Entry]
    var history: VMSetupHistory?

    init(plan: VMSetupPlan, supportsGuest: Bool) {
        id = plan.id
        if supportsGuest, plan.reviewsUnattendedUse == true { unattendedUse = .pending }
        var entries: [GuestSetupPlan.Step] = [.restore, .administrator]
        if supportsGuest { entries.append(.guest) }
        if plan.softwareJobs != nil { entries.append(.software) }
        for tool in GuestDeveloperTool.allCases where plan.installers?.selectedTools.contains(tool) == true {
            entries.append(.init(tool))
        }
        if plan.installers?.additionalFiles.isEmpty == false { entries.append(.additionalFiles) }
        steps = Dictionary(uniqueKeysWithValues: entries.map { ($0, .init(id: $0, status: .pending)) })
        steps[.restore]?.status = .complete
    }

    mutating func recordRestore(at date: Date) {
        var history = history ?? VMSetupHistory()
        history.record(.restore, event: .init(status: .complete, date: date))
        self.history = history
    }

    mutating func recordHistory(since previous: Self, at date: Date, reason: VMSetupHistory.Reason? = nil) {
        let before = previous.snapshot(bootID: nil).checklist
        let after = snapshot(bootID: nil).checklist
        var history = history ?? VMSetupHistory()
        for step in after where before.first(where: { $0.id == step.id })?.status != step.status {
            let detail = step.status == .paused || (step.status == .pending && reason == .retryRequested) ? reason : nil
            history.record(step.id, event: .init(status: step.status, date: date, reason: detail))
        }
        if !history.isEmpty { self.history = history }
    }

    func snapshot(bootID: UUID?, additionalFilesMounted: Bool = false) -> GuestSetupPlan {
        var restartSnapshot = restart?.snapshot
        if restartSnapshot?.baselineConsoleUser == nil { restartSnapshot?.baselineConsoleUser = unattendedConsoleUser }
        return .init(
            id: id, bootID: bootID, steps: GuestSetupPlan.Step.allCases.compactMap { steps[$0] },
            additionalFilesMounted: additionalFilesMounted && bootID != nil && bootID == additionalFilesBootID,
            restart: restartSnapshot, unattendedUse: unattendedUse)
    }

    mutating func completeAccount(guest: Bool) {
        steps[.administrator]?.status = .complete
        if guest { steps[.guest]?.status = .complete }
    }

    mutating func observeSoftware(_ queue: GuestInstallationQueue, required: Set<UUID>) {
        guard let entry = steps[.software], entry.status != .complete else { return }
        if queue.completed(required) {
            steps[.software]?.status = .complete
            steps[.software]?.detail = nil
            return
        }
        let jobs = queue.jobs.filter { required.contains($0.id) }
        if let problem = jobs.first(where: {
            $0.state == .failed || $0.state == .interrupted || $0.state == .manual || $0.state == .canceled
        }) {
            steps[.software]?.status = .paused
            steps[.software]?.detail = "\(problem.target.title) · \(problem.title)"
        } else if jobs.count != required.count {
            steps[.software]?.status = .paused
            steps[.software]?.detail = "A required installation is missing. Review the installation queue."
        } else {
            steps[.software]?.status = queue.running == nil ? .waitingForGuest : .installing
            steps[.software]?.detail = queue.running?.target.title ?? queue.waiting.first?.title
        }
    }

    mutating func observeRestart(_ evidence: GuestSetupPlan.RestartEvidence) {
        guard restart != nil, steps.values.allSatisfy({ $0.status == .complete }) else { return }
        if let unattendedConsoleUser, unattendedConsoleUser != evidence.consoleUser { return }
        if unattendedUse == .pending {
            guard evidence.consoleUser != 0, evidence.unattendedSettingsReady == true else { return }
            unattendedUse = .configured
            unattendedConsoleUser = evidence.consoleUser
        }
        if unattendedUse == .configured, let baseline = restart?.baseline,
            restart?.verifiedGuestBoot == nil, baseline.consoleUser == evidence.consoleUser,
            baseline.guestBoot != evidence.guestBoot
        {
            guard let ready = evidence.unattendedSettingsReady else { return }
            if !ready {
                unattendedUse = .pending
                restart = VMSetupRestart()
                return
            }
        }
        restart?.observe(evidence)
    }

    mutating func observeUnattendedSupport(_ supported: Bool?) {
        guard unattendedUse != nil else { return }
        if supported == true {
            hasUnattendedGuestSupport = true
        } else if supported == false, hasUnattendedGuestSupport != true, unattendedUse == .pending {
            keepCurrentUnattendedSettings()
        }
    }

    mutating func keepCurrentUnattendedSettings(consoleUser: UInt32? = nil) {
        guard unattendedUse != nil, let restart, restart.verifiedGuestBoot == nil,
            unattendedConsoleUser == nil || unattendedConsoleUser == consoleUser,
            steps.values.allSatisfy({ $0.status == .complete })
        else { return }
        unattendedConsoleUser = consoleUser
        unattendedUse = .keptCurrent
    }

    func pendingMedia(from selection: VMInstallerSelection) -> VMInstallerSelection {
        .init(tools: [:], additionalFiles: steps[.additionalFiles]?.status == .pending ? selection.additionalFiles : [])
    }

    mutating func claim(_ selection: VMInstallerSelection, bootID: UUID) {
        if !selection.additionalFiles.isEmpty { additionalFilesBootID = bootID }
    }

    mutating func pauseMedia() {
        steps[.additionalFiles]?.status = .paused
        steps[.additionalFiles]?.detail = "AgentVM could not prepare the saved files. Choose them again in Manager."
    }

    mutating func retryPausedFiles() {
        steps[.additionalFiles]?.status = .pending
        steps[.additionalFiles]?.detail = nil
    }

    mutating func completeAdditionalFiles(bootID: UUID) {
        guard bootID == additionalFilesBootID, steps[.additionalFiles]?.status == .pending else { return }
        steps[.additionalFiles]?.status = .complete
    }
}
