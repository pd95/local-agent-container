import Foundation

struct VMSetupProgress: Codable, Equatable, Sendable {
    static let filename = "setup-progress.json"

    let id: UUID
    var toolBootID: UUID?
    var lastToolJobID: UUID?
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
            toolJobID: lastToolJobID, restart: restartSnapshot, unattendedUse: unattendedUse)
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

    mutating func interruptTools(currentBootID: UUID?) {
        guard let toolBootID, toolBootID != currentBootID else { return }
        for key in GuestDeveloperTool.allCases.map(GuestSetupPlan.Step.init) {
            guard let status = steps[key]?.status, [.waitingForGuest, .approval, .installing].contains(status) else {
                continue
            }
            steps[key]?.status = .paused
            steps[key]?.detail = "The VM stopped before installation was verified."
        }
        self.toolBootID = nil
    }

    func pendingMedia(from selection: VMInstallerSelection) -> VMInstallerSelection {
        media(from: selection, matching: .pending)
    }

    func pausedMedia(from selection: VMInstallerSelection) -> VMInstallerSelection {
        media(from: selection, matching: .paused)
    }

    private func media(from selection: VMInstallerSelection, matching status: GuestSetupPlan.Status)
        -> VMInstallerSelection
    {
        let online = selection.requestedOnlineTools.filter { steps[.init($0)]?.status == status }
        return VMInstallerSelection(
            tools: selection.tools.filter { steps[.init($0.key)]?.status == status },
            additionalFiles: steps[.additionalFiles]?.status == status ? selection.additionalFiles : [],
            onlineTools: online.isEmpty ? nil : online,
            xcodeAgreement: steps[.xcode]?.status == status ? selection.xcodeAgreement : nil)
    }

    func installerBatch(from selection: VMInstallerSelection, networkConnected: Bool) -> VMInstallerSelection {
        let pending = pendingMedia(from: selection)
        let cltPaused = pausedMedia(from: selection).requestedOnlineTools.contains(.commandLineTools)
        guard pending.needsNetwork || cltPaused else { return pending }
        let local = pending.tools.filter { $0.key != .homebrew }
        return .init(
            tools: local, additionalFiles: pending.additionalFiles,
            onlineTools: networkConnected ? pending.onlineTools : nil, xcodeAgreement: pending.xcodeAgreement)
    }

    mutating func claim(_ selection: VMInstallerSelection, bootID: UUID) {
        if !selection.selectedTools.isEmpty {
            toolBootID = bootID
            lastToolJobID = bootID
        }
        if !selection.additionalFiles.isEmpty { additionalFilesBootID = bootID }
        for tool in selection.selectedTools { steps[.init(tool)]?.status = .waitingForGuest }
    }

    mutating func pauseMedia(_ selection: VMInstallerSelection) {
        var keys = selection.selectedTools.map(GuestSetupPlan.Step.init)
        if !selection.additionalFiles.isEmpty { keys.append(.additionalFiles) }
        for key in keys {
            steps[key]?.status = .paused
            steps[key]?.detail = "AgentVM could not prepare the saved media. Check the selected files in Manager."
        }
    }

    mutating func retryPaused() {
        for key in Array(steps.keys) where steps[key]?.status == .paused {
            steps[key]?.status = .pending
            steps[key]?.detail = nil
        }
    }

    mutating func record(_ report: GuestDeveloperToolsReport) {
        guard report.jobID == toolBootID else { return }
        let verifiedResults =
            report.phase == .complete
            || (report.phase == .interrupted && report.hasVerifiedResults == true)
            || (report.phase == .failed && report.message == nil && report.results.contains { $0.failure != nil })
        for key in GuestDeveloperTool.allCases {
            let step = GuestSetupPlan.Step(key)
            guard let status = steps[step]?.status, [.waitingForGuest, .approval, .installing].contains(status) else {
                continue
            }
            if report.phase.isFinished {
                let result = report.results.first { $0.tool == key }
                if verifiedResults, let result, let version = result.version, result.failure == nil {
                    if result.needsFirstLaunch == true, result.build == nil {
                        steps[step]?.status = .paused
                        steps[step]?.detail = "The installed Xcode build could not be verified."
                        continue
                    }
                    steps[step]?.status = result.needsFirstLaunch == true ? .firstLaunch : .complete
                    steps[step]?.version = version
                    steps[step]?.build = result.build
                    steps[step]?.detail = nil
                } else if key == .xcode, let installed = result?.xcodeBuild, installed.isValid {
                    steps[step]?.status = .firstLaunch
                    steps[step]?.version = installed.version
                    steps[step]?.build = installed.build
                    steps[step]?.signedXcode = installed
                    steps[step]?.detail = result?.failure ?? "Xcode installed · Setup incomplete"
                } else {
                    steps[step]?.status = .paused
                    steps[step]?.detail = result?.failure ?? report.message ?? "Installation needs to be retried."
                }
            } else if report.phase == .approval {
                steps[step]?.status = .approval
            } else if report.phase == .installing {
                steps[step]?.status = report.currentTool == key ? .installing : .waitingForGuest
            }
        }
        if report.phase.isFinished { toolBootID = nil }
    }

    mutating func completeAdditionalFiles(bootID: UUID) {
        guard bootID == additionalFilesBootID, steps[.additionalFiles]?.status == .pending else { return }
        steps[.additionalFiles]?.status = .complete
    }
}
