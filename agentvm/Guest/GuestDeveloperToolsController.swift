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

    func receive(_ id: UUID) -> Bool {
        guard report?.jobID != id, work == nil, GuestInstall.isInstalled else { return false }
        hasManagedJob = true
        let result = GuestDeveloperToolsWorker.resultFile(id)
        let saved = Self.read(result, id: id, owner: geteuid())
        if let saved, saved.phase.isFinished {
            report = saved
            return false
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
        do {
            _ = try GuestDeveloperToolsJob.read(from: share, id: id)
            let folder = result.deletingLastPathComponent()
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            if let saved {
                report = saved
            } else {
                let initial = GuestDeveloperToolsReport(jobID: id, phase: .approval)
                try JSONEncoder().encode(initial).write(to: result, options: .withoutOverwriting)
                report = initial
                process = try launchAuthorization(id)
            }
        } catch {
            report = .init(
                jobID: id, phase: .failed, message: "Could not start the selected Developer Tools installation.")
            return true
        }
        work = Task { await monitor(id: id, process: process) }
        return true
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

    private func monitor(id: UUID, process: Process?) async {
        defer { work = nil }
        let deadline = ContinuousClock.now + .seconds(3860)
        let result = GuestDeveloperToolsWorker.resultFile(id)
        let progress = GuestDeveloperToolsWorker.progressFile(id)
        while !Task.isCancelled, ContinuousClock.now < deadline {
            if let current = Self.read(result, id: id, owner: geteuid()) {
                report = current
                if current.phase.isFinished { return }
            }
            if let current = Self.read(progress, id: id, owner: 0) { report = current }
            if process?.isRunning == false { break }
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
        }
        report = .init(jobID: id, phase: .interrupted, results: report?.results ?? [])
        if let report, let data = try? JSONEncoder().encode(report) { try? data.write(to: result, options: .atomic) }
    }

    private static func read(_ url: URL, id: UUID, owner: uid_t) -> GuestDeveloperToolsReport? {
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
