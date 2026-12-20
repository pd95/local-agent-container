import Darwin
import Foundation
import Observation

@MainActor
@Observable
final class GuestDeveloperToolsController {
    private(set) var report: GuestDeveloperToolsReport?
    private(set) var hasManagedJob = false
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var waitingForManifest: (id: UUID, deadline: ContinuousClock.Instant)?

    func canUninstall() -> Bool {
        guard work == nil, waitingForManifest == nil else { return false }
        do {
            guard let job = try GuestDeveloperToolsJob.mountedJob(), !job.selectedTools.isEmpty else { return true }
            let saved = Self.readReport(GuestDeveloperToolsWorker.resultFile(job.id), id: job.id, owner: geteuid())
            return saved?.phase.isFinished == true && saved?.phase != .interrupted
        } catch {
            return false
        }
    }

    func receive(_ id: UUID) -> Bool {
        guard report?.jobID != id, work == nil, GuestInstall.isInstalled else { return false }
        hasManagedJob = true
        let result = GuestDeveloperToolsWorker.resultFile(id)
        if let saved = Self.readReport(result, id: id, owner: geteuid()) {
            report = saved
            if saved.phase.isFinished { return false }
            startMonitor(id: id, process: nil, timeout: .seconds(6700))
            return true
        }
        let share = GuestDeveloperToolsJob.guestShare
        if !FileManager.default.fileExists(atPath: share.appending(path: GuestDeveloperToolsJob.filename).path) {
            if waitingForManifest?.id != id {
                waitingForManifest = (id, ContinuousClock.now + .seconds(6))
            }
            if let deadline = waitingForManifest?.deadline, ContinuousClock.now < deadline { return false }
        }
        waitingForManifest = nil
        var process: Process?
        var timeout: Duration = .seconds(3860)
        var launchFailure: String?
        do {
            let folder = result.deletingLastPathComponent()
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let job = try GuestDeveloperToolsJob.read(from: share, id: id).job
            if job.needsNetwork { timeout = .seconds(6700) }
            let needsApproval = !job.administratorMedia.isEmpty
            let firstUserTool = GuestDeveloperTool.installationOrder.first(where: job.userTools.contains)
            let initial = GuestDeveloperToolsReport(
                jobID: id, phase: needsApproval ? .approval : .installing,
                currentTool: needsApproval ? nil : firstUserTool,
                currentToolIsOnline: !needsApproval && firstUserTool.map(job.requestedOnlineTools.contains) == true
                    ? true : nil)
            try JSONEncoder().encode(initial).write(to: result, options: .withoutOverwriting)
            report = initial
            process = try launchAuthorization(id)
        } catch let error as CocoaError where error.code == .fileWriteFileExists {
            // Another Guest process created the result. Attach to its worker.
        } catch {
            launchFailure = "Could not start the selected Developer Tools installation."
        }
        startMonitor(id: id, process: process, timeout: timeout, launchFailure: launchFailure)
        return true
    }

    private func startMonitor(id: UUID, process: Process?, timeout: Duration, launchFailure: String? = nil) {
        let now = ContinuousClock.now
        // A newly spawned authorizer needs time to acquire its claim.
        work = Task {
            await monitor(
                id: id, process: process, deadline: now + timeout, claimDeadline: now + .seconds(6),
                launchFailure: launchFailure)
        }
    }

    private func launchAuthorization(_ id: UUID) throws -> Process {
        guard let executable = Bundle.main.executableURL else {
            throw GuestDeveloperToolsError("Could not locate AgentVM-Guest.")
        }
        let process = Process()
        process.executableURL = executable
        process.arguments = [GuestDeveloperToolsWorker.authorizeArgument, id.uuidString]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }

    private func monitor(
        id: UUID, process: Process?, deadline: ContinuousClock.Instant, claimDeadline: ContinuousClock.Instant,
        launchFailure: String?
    ) async {
        defer { work = nil }
        let result = GuestDeveloperToolsWorker.resultFile(id)
        let progress = GuestDeveloperToolsWorker.progressFile(id)
        while !Task.isCancelled {
            if let current = Self.readReport(result, id: id, owner: geteuid()) {
                report = current
                if current.phase.isFinished { return }
            }
            if let current = Self.readReport(progress, id: id, owner: 0) { report = current }
            let now = ContinuousClock.now
            if now >= deadline || (now >= claimDeadline && process?.isRunning != true) {
                let finished = GuestDeveloperToolsWorker.withIdleAuthorization(id) {
                    if let final = Self.readReport(result, id: id, owner: geteuid()), final.phase.isFinished {
                        report = final
                        return
                    }
                    let final = GuestDeveloperToolsReport(
                        jobID: id, phase: launchFailure == nil ? .interrupted : .failed,
                        results: report?.results ?? [], message: launchFailure)
                    if let data = try? JSONEncoder().encode(final) { try? data.write(to: result, options: .atomic) }
                    report = final
                }
                if finished { return }
            }
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
        }
    }

    static func readReport(_ url: URL, id: UUID, owner: uid_t) -> GuestDeveloperToolsReport? {
        guard let (file, size) = try? GuestDeveloperToolsJob.openFile(url) else { return nil }
        defer { try? file.close() }
        var info = stat()
        guard size <= 2048, fstat(file.fileDescriptor, &info) == 0, info.st_uid == owner, info.st_mode & 0o022 == 0,
            let data = try? file.read(upToCount: 2049), data.count <= 2048,
            let report = try? JSONDecoder().decode(GuestDeveloperToolsReport.self, from: data),
            report.jobID == id, report.isValid
        else { return nil }
        return report
    }
}
