import Darwin
import Foundation

extension VMRuntime {
    private var setupProgressFile: URL { directory.appending(path: VMSetupProgress.filename) }
    private var setupProgressLimit: Int { 1_048_576 }

    private func readSetupProgress() throws -> VMSetupProgress {
        guard let plan = record.setupPlan,
            let (file, size) = try? GuestDeveloperToolsJob.openFile(setupProgressFile)
        else { throw AgentVMError("Could not read saved setup progress.") }
        defer { try? file.close() }
        var info = stat()
        let expected = VMSetupProgress(plan: plan, supportsGuest: record.supportsAgentVMGuest).steps.keys
        let limit = setupProgressLimit
        guard fstat(file.fileDescriptor, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0,
            (1...Int64(limit)).contains(size), let data = try file.read(upToCount: limit + 1), data.count <= limit,
            let progress = try? JSONDecoder().decode(VMSetupProgress.self, from: data), progress.id == plan.id,
            progress.replacementMedia.map({ $0.id == plan.id }) ?? true,
            Set(progress.steps.keys) == Set(expected),
            progress.steps.allSatisfy({ $0.key == $0.value.id })
        else { throw AgentVMError("Could not verify saved setup progress.") }
        return progress
    }

    // Launch/runner leases precede this lock. Never call into a launch or wait for a runner while holding it.
    private func updateSetupProgress(
        reason: VMSetupHistory.Reason? = nil, _ update: (inout VMSetupProgress) throws -> Void
    ) throws {
        let lock = try VMFileLock(at: directory.appending(path: "setup-progress.lock"), wait: true)
        defer { lock.release() }
        let original = try readSetupProgress()
        var progress = original
        try update(&progress)
        if progress != original {
            progress.recordHistory(since: original, at: .now, reason: reason)
            let encoder = JSONEncoder()
            var encoded = try encoder.encode(progress)
            if encoded.count > setupProgressLimit, progress.history != nil {
                progress.history = nil
                encoded = try encoder.encode(progress)
            }
            guard encoded.count <= setupProgressLimit else { throw AgentVMError("Too many saved installer files.") }
            try encoded.write(to: setupProgressFile, options: .atomic)
        }
    }

    func setupHistory() throws -> VMSetupHistory? {
        try readSetupProgress().history
    }

    func setupSnapshot(boot: VMBoot?) throws -> GuestSetupPlan {
        var progress = try readSetupProgress()
        reconcile(&progress, bootID: boot?.id)
        if let required = record.setupPlan?.softwareJobs {
            progress.observeSoftware(try installationQueue.read(), required: required)
        }
        if let journal = try? readGuestSetupJournal(), journal.provesCompletion {
            progress.completeAccount(guest: true)
        } else if (try? recordedFirstStartup()) != nil {
            progress.completeAccount(guest: false)
        }
        var snapshot = progress.snapshot(
            bootID: boot?.id, additionalFilesMounted: boot?.additionalInstallerFiles == true)
        if let installers = progress.replacementMedia?.installers ?? record.setupPlan?.installers {
            snapshot.onlineTools = installers.onlineTools
            snapshot.requiresXcodeSetup = installers.xcodeAgreement != nil ? true : nil
            if progress.toolBootID == nil {
                let pending = progress.pendingMedia(from: installers)
                if pending.needsNetwork { snapshot.requiredNetworkOnNextStart = true }
                let cltPaused = progress.pausedMedia(from: installers).requestedOnlineTools.contains(.commandLineTools)
                if !pending.needsNetwork && pending.needsOfflineBoot && !cltPaused {
                    snapshot.requiredNetworkOnNextStart = false
                }
            }
        }
        return snapshot
    }

    private func reconcile(_ progress: inout VMSetupProgress, bootID: UUID?, recordingAt time: Date? = nil) {
        if let job = progress.toolBootID, let report = VMDeveloperToolsRun.readPersistedStatus(in: self),
            report.jobID == job, report.phase.isFinished
        {
            let beforeReport = progress
            progress.record(report)
            if let time {
                progress.recordHistory(since: beforeReport, at: time, reason: .init(report: report))
            }
        }
        let beforeInterruption = progress
        progress.interruptTools(currentBootID: bootID)
        if let time {
            progress.recordHistory(since: beforeInterruption, at: time, reason: .installationInterrupted)
        }
    }

    func recordSetupBootEnded(_ bootID: UUID) throws {
        guard record.setupPlan != nil else { return }
        try updateSetupProgress { progress in
            guard progress.toolBootID == bootID else { return }
            reconcile(&progress, bootID: nil, recordingAt: .now)
        }
    }

    @MainActor
    func stageSavedSetup(
        bootID: UUID, requirement: VMStartRequirement
    ) async throws -> VMDeveloperToolsRun.Staged? {
        guard let plan = record.setupPlan, plan.installers != nil else { return nil }
        let progress: VMSetupProgress
        do {
            try updateSetupProgress { reconcile(&$0, bootID: nil, recordingAt: .now) }
            progress = try readSetupProgress()
        } catch {
            NSLog("Could not recover saved setup progress: %@", error.localizedDescription)
            return nil
        }
        let media = progress.replacementMedia ?? plan
        guard let installers = media.installers else { return nil }
        let selection = progress.pendingMedia(from: installers)
        guard !selection.isEmpty else { return nil }
        guard selection.selectedTools.isEmpty else {
            throw AgentVMError("This setup uses a retired installation plan. Recreate the VM using Install Software.")
        }
        var staged: VMDeveloperToolsRun.Staged?
        do {
            try media.verifySources(for: selection)
            staged = try await stageInstallers(selection, bootID: bootID, requirement: requirement)
            try media.verifySources(for: selection)
            try updateSetupProgress { $0.claim(selection, bootID: bootID) }
            return staged
        } catch is CancellationError {
            try? staged?.remove()
            throw CancellationError()
        } catch {
            try? staged?.remove()
            try? updateSetupProgress(reason: .savedMediaUnavailable) { $0.pauseMedia(selection) }
            NSLog("Could not stage saved setup media: %@", error.localizedDescription)
            return nil
        }
    }

    func saveSetupToolProgress(_ report: GuestDeveloperToolsReport) throws {
        guard record.setupPlan != nil else { return }
        try updateSetupProgress(reason: .init(report: report)) { $0.record(report) }
    }

    func saveSetupShareFailure(bootID: UUID) throws {
        guard record.setupPlan != nil else { return }
        try updateSetupProgress(reason: .installerShareUnavailable) { progress in
            guard progress.additionalFilesBootID == bootID, progress.steps[.additionalFiles]?.status == .pending
            else { return }
            progress.steps[.additionalFiles]?.status = .paused
            progress.steps[.additionalFiles]?.detail = "AgentVM Installers could not be attached."
        }
    }

    func recordSetupGuestContact(
        _ action: GuestSetupPlan.Action?, restartEvidence: GuestSetupPlan.RestartEvidence?,
        supportsUnattendedUse: Bool? = nil, boot: VMBoot
    ) throws {
        guard let plan = record.setupPlan else { return }
        let queue = try plan.softwareJobs.map { _ in try installationQueue.read() }
        try updateSetupProgress { progress in
            progress.completeAccount(guest: true)
            if let required = plan.softwareJobs, let queue {
                progress.observeSoftware(queue, required: required)
            }
            progress.observeUnattendedSupport(supportsUnattendedUse)
            if let action, action.planID == plan.id, action.bootID == boot.id {
                switch action.kind {
                case .additionalFilesDone:
                    if boot.additionalInstallerFiles == true { progress.completeAdditionalFiles(bootID: boot.id) }
                case .xcodeReady:
                    if progress.steps[.xcode]?.status == .firstLaunch { progress.steps[.xcode]?.status = .complete }
                case .keepCurrentUnattendedSettings:
                    guard supportsUnattendedUse == true, let restartEvidence, restartEvidence.consoleUser != 0 else {
                        break
                    }
                    let baseline = progress.restart?.baseline
                    let reviewingRestart =
                        progress.unattendedUse == .configured && baseline?.consoleUser == restartEvidence.consoleUser
                        && baseline?.guestBoot != restartEvidence.guestBoot
                    if progress.unattendedUse == .pending || reviewingRestart {
                        progress.keepCurrentUnattendedSettings(consoleUser: restartEvidence.consoleUser)
                    }
                }
            }
            if let restartEvidence { progress.observeRestart(restartEvidence) }
        }
        if let required = plan.softwareJobs, queue?.setupJobs == required, queue?.completed(required) == true {
            try installationQueue.update { $0.releaseSetupJobs(required) }
        }
    }

    func completeManualSetupStep(_ step: GuestSetupPlan.Step, bootID: UUID? = nil) throws {
        guard record.setupPlan != nil else { return }
        let launch = try VMFileLock(at: directory.appending(path: "launch.lock"))
        defer { launch.release() }
        if step != .administrator || record.supportsAgentVMGuest {
            guard step == .additionalFiles, let boot = status(), boot.id == bootID,
                boot.additionalInstallerFiles == true
            else { throw AgentVMError("The VM’s Additional Files are no longer available in this boot.") }
        }
        try updateSetupProgress { progress in
            if step == .additionalFiles, let bootID {
                progress.completeAdditionalFiles(bootID: bootID)
            } else if progress.steps[step]?.status == .pending {
                progress.steps[step]?.status = .complete
            }
        }
    }

    func pausedSetupMedia() throws -> VMInstallerSelection? {
        var progress = try readSetupProgress()
        reconcile(&progress, bootID: status()?.id)
        guard let media = progress.replacementMedia?.installers ?? record.setupPlan?.installers else { return nil }
        let paused = progress.pausedMedia(from: media)
        return paused.isEmpty ? nil : paused
    }

    func retrySavedSetup(replacing selected: VMInstallerSelection) throws {
        let leases = try lockStoppedRecord(busy: "Shut down the VM to retry setup.")
        defer { for lease in leases.reversed() { lease.release() } }
        try selected.validate(
            guestMajor: guestVersion?.major ?? 0, sharedFolders: record.sharedFolders ?? [])
        try updateSetupProgress(reason: .retryRequested) { progress in
            reconcile(&progress, bootID: nil, recordingAt: .now)
            guard let media = progress.replacementMedia ?? record.setupPlan, let previous = media.installers else {
                throw AgentVMError("Saved setup media is unavailable.")
            }
            let paused = progress.pausedMedia(from: previous)
            guard selected.selectedTools == paused.selectedTools,
                selected.additionalFiles.isEmpty == paused.additionalFiles.isEmpty
            else { throw AgentVMError("Choose replacement media for all paused steps.") }

            let replaced = paused.selectedTools
            let retainedLocal = previous.tools.filter { !replaced.contains($0.key) }
            let online = previous.requestedOnlineTools.subtracting(replaced).union(selected.requestedOnlineTools)
            let updated = VMInstallerSelection(
                tools: retainedLocal.merging(selected.tools) { _, replacement in replacement },
                additionalFiles: paused.additionalFiles.isEmpty ? previous.additionalFiles : selected.additionalFiles,
                onlineTools: online.isEmpty ? nil : online,
                xcodeAgreement: replaced.contains(.xcode) ? selected.xcodeAgreement : previous.xcodeAgreement)
            let selectedMedia = try VMSetupPlan(id: media.id, installers: selected)
            let sources = media.sources.merging(selectedMedia.sources) { _, new in new }
            progress.replacementMedia = VMSetupPlan(
                id: media.id, installers: updated, sources: sources)
            progress.retryPaused()
        }
    }
}
