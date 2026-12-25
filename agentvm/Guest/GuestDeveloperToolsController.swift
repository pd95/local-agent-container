import Darwin
import Foundation
import Observation

@MainActor
@Observable
final class GuestInstallerController {
    var showingPicker = false
    private(set) var items: [GuestInstallerItem] = []
    private(set) var installed: GuestToolInstallation?
    private(set) var busy = false
    private(set) var message: String?
    private(set) var problem: String?
    @ObservationIgnored private var polling = false
    @ObservationIgnored private var lastSession: GuestShutdown.Session?
    @ObservationIgnored private var inventoryDue = true
    @ObservationIgnored private var watchers: [DispatchSourceFileSystemObject] = []
    @ObservationIgnored private var verifiedCodex: (version: String, file: GuestInstallerFile)?

    private var applicationFolders: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [URL(filePath: "/Applications"), home.appending(path: "Applications")]
    }

    func refreshInventory() { inventoryDue = true }

    private func watchApplications() {
        guard watchers.isEmpty else { return }
        for folder in applicationFolders {
            let fd = open(folder.path, O_EVTONLY | O_CLOEXEC)
            guard fd >= 0 else { continue }
            let watcher = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
            watcher.setCancelHandler { close(fd) }
            watcher.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    self?.inventoryDue = true
                    guard let self else { return }
                    for watcher in self.watchers { watcher.cancel() }
                    self.watchers.removeAll()
                }
            }
            watcher.resume()
            watchers.append(watcher)
        }
    }

    private func publishInventory(session: GuestShutdown.Session) async {
        inventoryDue = false
        watchApplications()
        let directories = applicationFolders
        do {
            var entries = try await Task.detached(priority: .utility) {
                try GuestSoftwareInventory.applications(in: directories)
            }.value
            for tool in GuestDeveloperTool.installationOrder {
                let status = await GuestToolInstallation.detect(tool)
                guard status != .unavailable else { throw GuestDeveloperToolsError("Could not verify \(tool.title).") }
                guard case .installed(let version, _, _) = status else { continue }
                let executable = GuestToolInstallation.codexExecutable.resolvingSymlinksInPath()
                let managed =
                    tool == .codex && verifiedCodex?.version == version
                    && (try? verifiedCodex?.file.checkedURL()) == executable
                if tool == .codex && !managed { verifiedCodex = nil }
                let entry = GuestSoftwareInventory.Entry(
                    id: tool.rawValue, name: tool.title, version: version, managed: managed ? true : nil)
                entries.append(entry)
            }
            _ = try await GuestInstallerWire.send(.inventory(entries), session: session)
        } catch {
            _ = try? await GuestInstallerWire.send(.inventoryFailed, session: session)
        }
    }

    func poll(session: GuestShutdown.Session, show: @escaping @MainActor () -> Void) {
        guard !polling, !busy, !showingPicker else { return }
        polling = true
        Task {
            defer { polling = false }
            guard let result = try? await GuestInstallerWire.send(.poll, session: session) else {
                lastSession = nil
                return
            }
            if lastSession != session {
                lastSession = session
                inventoryDue = true
            }
            if case .refreshInventory = result { inventoryDue = true }
            if case .install(let id, let item) = result,
                item.isValid, !busy, !showingPicker
            {
                await install(item, session: session, managerRequest: id)
                if problem != nil { show() }
            }
            if inventoryDue, !busy { await publishInventory(session: session) }
        }
    }

    func refresh(session: GuestShutdown.Session) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        problem = nil
        installed = await GuestToolInstallation.detect(.codex)
        do {
            guard case .catalog(let entries) = try await GuestInstallerWire.send(.catalog, session: session),
                entries.allSatisfy(\.isValid)
            else { throw GuestDeveloperToolsError("Could not read the Mac installer library.") }
            items = entries
        } catch {
            items = []
            problem = error.localizedDescription
        }
    }

    func install(_ item: GuestInstallerItem, session: GuestShutdown.Session, managerRequest: UUID? = nil) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        let request = managerRequest ?? UUID()
        message = "Preparing installer…"
        problem = nil
        do {
            let operation = GuestInstallerWire.Operation.prepare(
                request: request, item: item.id, fromManager: managerRequest != nil)
            guard case .ready(let media) = try await GuestInstallerWire.send(operation, session: session),
                media.tool == .codex, media.bytes == item.bytes
            else { throw GuestDeveloperToolsError("The selected installer changed. Refresh and choose again.") }
            message = "Installing Codex CLI…"
            let version = try await Task.detached(priority: .userInitiated) {
                try await Self.installCodex(media, request: request, expectedVersion: item.version)
            }.value
            try await release(request, session: session)
            message = "Verifying installation…"
            installed = await GuestToolInstallation.detect(.codex)
            guard case .installed(let actual, _, true) = installed, actual == version, version == item.version
            else { throw GuestDeveloperToolsError("Could not verify the installed Codex CLI version.") }
            showingPicker = false
            _ = try await GuestInstallerWire.send(.finish(request: request, version: actual), session: session)
            let executable = GuestToolInstallation.codexExecutable.resolvingSymlinksInPath()
            if let file = try? GuestInstallerFile(executable) { verifiedCodex = (actual, file) }
            inventoryDue = true
            message = "Codex CLI \(actual) installed."
        } catch {
            try? await release(request, session: session)
            _ = try? await GuestInstallerWire.send(.finish(request: request, version: nil), session: session)
            message = nil
            problem = error.localizedDescription
        }
    }

    private func release(_ request: UUID, session: GuestShutdown.Session) async throws {
        guard case .accepted = try await GuestInstallerWire.send(.release(request: request), session: session)
        else { throw GuestDeveloperToolsError("Could not release the installer.") }
    }

    private nonisolated static func installCodex(
        _ media: GuestDeveloperToolsJob.Media, request: UUID, expectedVersion: String?
    ) async throws -> String {
        let folder = GuestInstallerWire.directory.appending(path: request.uuidString)
        let deadline = ContinuousClock.now + .seconds(12)
        while !FileManager.default.fileExists(atPath: folder.appending(path: media.fileName).path),
            .now < deadline
        {
            try await Task.sleep(for: .milliseconds(250))
        }
        try GuestDeveloperToolsJob.verifyInstallerMount(at: folder)
        let archive = try GuestInstallerFile(media, in: folder)
        let work = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(
            at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: work) }
        let result = try GuestCodexArchiveInstaller(commands: .init(work: work))
            .install(archive, expectedVersion: expectedVersion)
        guard let version = result.version else { throw GuestDeveloperToolsError("Codex CLI version unavailable.") }
        return version
    }
}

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
