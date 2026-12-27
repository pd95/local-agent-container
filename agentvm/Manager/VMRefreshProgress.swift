import Darwin
import Foundation

struct VMRefreshProgress: Codable, Equatable, Sendable {
    let vmID: UUID
    let predecessor: UUID
    var generation = UUID()
    var restart = VMSetupRestart()
    var verifiedGuest: GuestSetupPlan.RestartEvidence?
    // Retain only the blockers needed to reject unfinished pre-queue refresh drafts.
    var unresolvedTools: Set<GuestDeveloperTool> = []
    var pendingXcode: GuestRefreshPlan.Xcode?
    var finalizedBootID: UUID?
    var queueRevision: UUID?
    var softwarePending: Bool?

    func requireSupportedInstallations() throws {
        guard unresolvedTools.isEmpty, pendingXcode == nil else {
            throw AgentVMError("This refresh has unfinished legacy installations. Create a new refresh draft.")
        }
    }

    mutating func observeQueue(_ queue: GuestInstallationQueue) {
        guard queue.vm == vmID, queue.revision != queueRevision else { return }
        if queueRevision == nil && queue.revision == vmID && queue.jobs.isEmpty { return }
        prepareForChanges()
        queueRevision = queue.revision
        softwarePending = queue.hasUnfinishedWork || queue.hasUnverifiedUpdates
        if softwarePending == false, let last = queue.jobs.last, let result = last.updateResult,
            case .macOS = last.update?.source, let original = last.session
        {
            restart.observe(.init(guestBoot: original.guestBoot, consoleUser: original.user))
            let evidence = GuestSetupPlan.RestartEvidence(
                guestBoot: result.session.guestBoot, consoleUser: result.session.user, guestSystem: result.system)
            observeRestart(evidence)
        }
    }

    func matchesQueue(_ queue: GuestInstallationQueue) -> Bool {
        guard queue.vm == vmID, !queue.hasUnfinishedWork, !queue.hasUnverifiedUpdates,
            unresolvedTools.isEmpty, pendingXcode == nil
        else {
            return false
        }
        if let queueRevision { return queueRevision == queue.revision && softwarePending != true }
        return queue.revision == vmID && queue.jobs.isEmpty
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
        try progress.requireSupportedInstallations()
        if progress.finalizedBootID != nil || installers?.hasAdditionalFiles == true {
            progress.prepareForChanges()
        }
        try writeRefreshProgress(progress)
        return .init(progress: progress, bootID: bootID)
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
