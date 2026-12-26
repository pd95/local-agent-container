import Darwin
import Foundation

struct VMRefreshProgress: Codable, Equatable, Sendable {
    let vmID: UUID
    let predecessor: UUID
    var generation = UUID()
    var restart = VMSetupRestart()
    var verifiedGuest: GuestSetupPlan.RestartEvidence?
    var toolJobID: UUID?
    var selectedTools: Set<GuestDeveloperTool> = []
    var unresolvedTools: Set<GuestDeveloperTool> = []
    var terminalToolJobID: UUID?
    var pendingXcode: GuestRefreshPlan.Xcode?
    var finalizedBootID: UUID?
    var queueRevision: UUID?
    var softwarePending: Bool?

    mutating func observeQueue(_ queue: GuestInstallationQueue) {
        guard queue.vm == vmID, queue.revision != queueRevision else { return }
        if queueRevision == nil && queue.revision == vmID && queue.jobs.isEmpty { return }
        prepareForChanges()
        queueRevision = queue.revision
        softwarePending = queue.hasUnfinishedWork
    }

    func matchesQueue(_ queue: GuestInstallationQueue) -> Bool {
        guard queue.vm == vmID, !queue.hasUnfinishedWork else { return false }
        if let queueRevision { return queueRevision == queue.revision && softwarePending != true }
        return queue.revision == vmID && queue.jobs.isEmpty
    }

    mutating func beginTools(_ jobID: UUID, selected: Set<GuestDeveloperTool>) {
        prepareForChanges()
        toolJobID = jobID
        selectedTools = selected
        unresolvedTools.formUnion(selected)
        if selected.contains(.xcode) { pendingXcode = nil }
    }

    mutating func prepareForChanges() {
        generation = UUID()
        restart = VMSetupRestart()
        verifiedGuest = nil
        finalizedBootID = nil
    }

    mutating func observeRestart(_ evidence: GuestSetupPlan.RestartEvidence) {
        restart.observe(evidence)
        guard restart.verifiedGuestBoot != nil, let baseline = restart.baseline,
            evidence.consoleUser == baseline.consoleUser, evidence.guestBoot != baseline.guestBoot
        else { return }
        verifiedGuest = evidence
    }

    mutating func recordTools(_ report: GuestDeveloperToolsReport) {
        guard report.jobID == toolJobID, report.jobID != terminalToolJobID, report.phase.isFinished else { return }
        terminalToolJobID = report.jobID
        if selectedTools.contains(.xcode), let result = report.results.first(where: { $0.tool == .xcode }),
            let installed = result.xcodeBuild, installed.isValid, result.failure != nil
        {
            pendingXcode = .init(version: installed.version, build: installed.build, signedXcode: installed)
            unresolvedTools.remove(.xcode)
        }
        guard report.phase == .complete else { return }
        for result in report.results where selectedTools.contains(result.tool) && result.failure == nil {
            guard let version = result.version else { continue }
            if result.needsFirstLaunch == true {
                guard let build = result.build else { continue }
                pendingXcode = .init(version: version, build: build)
            }
            unresolvedTools.remove(result.tool)
        }
    }
}

extension VMRuntime {
    private var refreshProgressFile: URL { directory.appending(path: "refresh-progress.json") }

    func startRefreshRun(bootID: UUID, installers: GuestDeveloperToolsJob?) throws -> VMRefreshRun? {
        guard record.refreshSourceRevisionID != nil else { return nil }
        if let bases = try? VMBaseStore(library: library).revisions(),
            VMBaseStore.publishedRevision(from: record, in: bases) != nil
        {
            return nil
        }
        guard var progress = try readRefreshProgress() else { return nil }
        progress.observeQueue(try installationQueue.read())
        let job = installers.flatMap { $0.selectedTools.isEmpty ? nil : $0 }
        if let job {
            // The new job's status exists before its runner publishes a boot, so a status read here would
            // mistake its initial report for an interrupted job.
            progress.beginTools(job.id, selected: job.selectedTools)
        } else {
            if progress.finalizedBootID != nil || installers?.hasAdditionalFiles == true {
                progress.prepareForChanges()
            }
            if let report = VMDeveloperToolsRun.readStatus(in: self) { progress.recordTools(report) }
        }
        try writeRefreshProgress(progress)
        return .init(progress: progress, bootID: bootID, activeToolJobID: job?.id)
    }

    func readRefreshProgress() throws -> VMRefreshProgress? {
        guard let predecessor = record.refreshSourceRevisionID, record.temporaryTest != true else { return nil }
        var info = stat()
        if lstat(refreshProgressFile.path, &info) != 0, errno == ENOENT {
            return .init(vmID: record.id, predecessor: predecessor)
        }
        let (file, size) = try GuestDeveloperToolsJob.openFile(refreshProgressFile)
        defer { try? file.close() }
        guard fstat(file.fileDescriptor, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0,
            size <= 4096, let data = try file.read(upToCount: 4097), data.count <= 4096,
            let progress = try? JSONDecoder().decode(VMRefreshProgress.self, from: data),
            progress.vmID == record.id, progress.predecessor == predecessor
        else { throw AgentVMError("Could not verify the saved refresh progress.") }
        return progress
    }

    func writeRefreshProgress(_ progress: VMRefreshProgress) throws {
        try library.write(progress, to: refreshProgressFile)
    }

    func refreshIsReadyToSave() -> Bool {
        guard let progress = try? readRefreshProgress(), let finalized = progress.finalizedBootID,
            let queue = try? installationQueue.read(), progress.matchesQueue(queue)
        else { return false }
        return hasCleanShutdown(bootID: finalized)
    }
}
