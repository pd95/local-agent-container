import Foundation

struct VMSetupProgress: Codable, Equatable, Sendable {
    static let filename = "setup-progress.json"

    let id: UUID
    var toolBootID: UUID?
    var lastToolJobID: UUID?
    var additionalFilesBootID: UUID?
    var replacementMedia: VMSetupPlan?
    var restart: VMSetupRestart?
    var steps: [GuestSetupPlan.Step: GuestSetupPlan.Entry]

    init(plan: VMSetupPlan, supportsGuest: Bool) {
        id = plan.id
        var entries: [GuestSetupPlan.Step] = [.restore, .administrator]
        if supportsGuest { entries.append(.guest) }
        for tool in GuestDeveloperTool.allCases where plan.installers?.tools[tool] != nil {
            entries.append(.init(tool))
        }
        if plan.installers?.additionalFiles.isEmpty == false { entries.append(.additionalFiles) }
        steps = Dictionary(uniqueKeysWithValues: entries.map { ($0, .init(id: $0, status: .pending)) })
        steps[.restore]?.status = .complete
    }

    func snapshot(bootID: UUID?, additionalFilesMounted: Bool = false) -> GuestSetupPlan {
        .init(
            id: id, bootID: bootID, steps: GuestSetupPlan.Step.allCases.compactMap { steps[$0] },
            additionalFilesMounted: additionalFilesMounted && bootID != nil && bootID == additionalFilesBootID,
            toolJobID: lastToolJobID, restart: restart?.snapshot)
    }

    mutating func completeAccount(guest: Bool) {
        steps[.administrator]?.status = .complete
        if guest { steps[.guest]?.status = .complete }
    }

    mutating func observeRestart(_ evidence: GuestSetupPlan.RestartEvidence) {
        guard steps.values.allSatisfy({ $0.status == .complete }) else { return }
        restart?.observe(evidence)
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
        VMInstallerSelection(
            tools: selection.tools.filter { steps[.init($0.key)]?.status == .pending },
            additionalFiles: steps[.additionalFiles]?.status == .pending ? selection.additionalFiles : [])
    }

    func pausedMedia(from selection: VMInstallerSelection) -> VMInstallerSelection {
        VMInstallerSelection(
            tools: selection.tools.filter { steps[.init($0.key)]?.status == .paused },
            additionalFiles: steps[.additionalFiles]?.status == .paused ? selection.additionalFiles : [])
    }

    mutating func claim(_ selection: VMInstallerSelection, bootID: UUID) {
        if !selection.tools.isEmpty {
            toolBootID = bootID
            lastToolJobID = bootID
        }
        if !selection.additionalFiles.isEmpty { additionalFilesBootID = bootID }
        for tool in selection.tools.keys { steps[.init(tool)]?.status = .waitingForGuest }
    }

    mutating func pauseMedia(_ selection: VMInstallerSelection) {
        var keys = selection.tools.keys.map(GuestSetupPlan.Step.init)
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
