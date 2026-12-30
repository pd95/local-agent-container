import AppKit
import Darwin
import Foundation
import Observation

struct GuestSoftwareInstallation: Sendable {
    let work: URL
    let media: GuestInstallerWire.Media
    private var files: FileManager { .default }

    func copyFromShare(_ directory: URL) throws -> URL {
        let source = directory.appending(path: media.fileName)
        let local = work.appending(path: media.fileName)
        if media.item.kind == .app {
            try GuestDeveloperToolsJob.verifyInstallerMount(at: source)
            let tree = try GuestInstallerTree(source)
            guard tree.bytes == media.bytes, tree.digest == media.digest else {
                throw GuestDeveloperToolsError("The shared application changed.")
            }
            try files.copyItem(at: source, to: local)
            guard try GuestInstallerTree(local) == tree else {
                throw GuestDeveloperToolsError("The copied application did not match.")
            }
        } else {
            let file = try GuestInstallerFile(media, in: directory)
            try files.copyItem(at: file.checkedURL(), to: local)
            _ = try GuestInstallerFile(media, in: work)
        }
        return local
    }

    func findApplications(in local: URL) throws -> [URL] {
        let commands = GuestDeveloperToolsCommand(work: work)
        switch media.item.kind {
        case .app:
            return [local]
        case .zip:
            let expanded = work.appending(path: "Expanded")
            try files.createDirectory(at: expanded, withIntermediateDirectories: false)
            _ = try commands.run("/usr/bin/tar", ["-xkf", local.path, "-C", expanded.path], timeout: .seconds(300))
            return try GuestInstallerTree.applications(in: expanded)
        case .dmg:
            let mount = files.temporaryDirectory.appending(path: "AgentVM-Mount-\(UUID().uuidString)")
            try files.createDirectory(at: mount, withIntermediateDirectories: false)
            defer { _ = rmdir(mount.path) }
            _ = try commands.run(
                "/usr/bin/hdiutil", ["attach", "-readonly", "-nobrowse", "-mountpoint", mount.path, local.path])
            let extracted = work.appending(path: "Applications")
            do {
                try files.createDirectory(at: extracted, withIntermediateDirectories: false)
                for app in try GuestInstallerTree.applications(in: mount) {
                    let tree = try GuestInstallerTree(app)
                    let folder = extracted.appending(path: UUID().uuidString)
                    try files.createDirectory(at: folder, withIntermediateDirectories: false)
                    let target = folder.appending(path: app.lastPathComponent)
                    try files.copyItem(at: app, to: target)
                    guard try GuestInstallerTree(target) == tree else {
                        throw GuestDeveloperToolsError("The application changed during copying.")
                    }
                }
            } catch {
                _ = try commands.run("/usr/bin/hdiutil", ["detach", mount.path])
                throw error
            }
            _ = try commands.run("/usr/bin/hdiutil", ["detach", mount.path])
            return try GuestInstallerTree.applications(in: extracted)
        default:
            return []
        }
    }

    func installApp(_ app: URL) throws -> String? {
        let infoPath = app.appending(path: "Contents/Info.plist")
        guard let info = GuestToolInstallation.boundedPlist(at: infoPath),
            let identifier = info["CFBundleIdentifier"] as? String, !identifier.isEmpty,
            let executable = info["CFBundleExecutable"] as? String, !executable.contains("/"),
            !executable.hasPrefix("."), !executable.isEmpty,
            files.isExecutableFile(atPath: app.appending(path: "Contents/MacOS/\(executable)").path)
        else { throw GuestDeveloperToolsError("Choose a complete macOS application.") }
        guard identifier != "local.agentctl.AgentVM.Guest" else {
            throw GuestDeveloperToolsError("Use AgentVM Setup to update Guest.")
        }
        let applications = files.homeDirectoryForCurrentUser.appending(path: "Applications")
        try files.createDirectory(at: applications, withIntermediateDirectories: true)
        var directory = stat()
        guard lstat(applications.path, &directory) == 0, directory.st_mode & S_IFMT == S_IFDIR,
            directory.st_uid == geteuid()
        else { throw GuestDeveloperToolsError("Could not verify your Applications folder.") }
        let target = applications.appending(path: app.lastPathComponent)
        let candidate = applications.appending(path: ".install-\(UUID().uuidString)")
        let source = try GuestInstallerTree(app)
        defer { try? files.removeItem(at: candidate) }
        try files.copyItem(at: app, to: candidate)
        guard try GuestInstallerTree(candidate) == source else {
            throw GuestDeveloperToolsError("The application changed while it was copied.")
        }
        guard renamex_np(candidate.path, target.path, UInt32(RENAME_EXCL)) == 0 else {
            throw GuestDeveloperToolsError("An app with this name is already installed. Check it in Applications.")
        }
        guard try GuestInstallerTree(target) == source else {
            throw GuestDeveloperToolsError("Could not verify the installed application.")
        }
        return (info["CFBundleShortVersionString"] as? String).flatMap { GuestDetails.isVersionText($0) ? $0 : nil }
    }

    @MainActor
    func openManually(_ local: URL) throws {
        let downloads = files.homeDirectoryForCurrentUser.appending(path: "Downloads")
        let folder = downloads.appending(path: "AgentVM-\(UUID().uuidString)")
        try files.createDirectory(
            at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let destination = folder.appending(path: local.lastPathComponent)
        try files.moveItem(at: local, to: destination)
        if media.item.kind == .pkg {
            guard NSWorkspace.shared.open(destination) else {
                throw GuestDeveloperToolsError("Open the package in Downloads to finish installation.")
            }
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([destination])
        }
    }
}

enum GuestPackageProcess {
    static var tools: GuestPackageTools {
        let files = FileManager.default
        let home = files.homeDirectoryForCurrentUser
        let root = home.appending(path: "Library/Application Support/AgentVM/Environments", directoryHint: .isDirectory)
        let python = [
            "/opt/homebrew/bin/python3", "/Library/Developer/CommandLineTools/usr/bin/python3",
            "/Library/Frameworks/Python.framework/Versions/Current/bin/python3",
        ].first { files.isExecutableFile(atPath: $0) }
        let brew = GuestHomebrewPackage.executable
        return GuestPackageTools(
            root: root, python: python.map { URL(filePath: $0) },
            brew: files.isExecutableFile(atPath: brew) ? URL(filePath: brew) : nil, run: run)
    }

    static func systemUpdateOffers() async -> [VMGuestSystem]? {
        await Task.detached(priority: .utility) {
            let executable = URL(filePath: "/usr/sbin/softwareupdate")
            guard let data = try? run(executable, ["--list"], timeout: .seconds(25)) else { return nil }
            return GuestSoftwareInventory.Check.softwareUpdateList(data)
        }.value
    }

    private static func run(_ executable: URL, _ arguments: [String]) throws -> Data {
        try run(executable, arguments, timeout: .seconds(600))
    }

    private static func run(_ executable: URL, _ arguments: [String], timeout: Duration) throws -> Data {
        try Task.checkCancellation()
        let work = FileManager.default.temporaryDirectory.appending(path: "avm-package-\(UUID())")
        try FileManager.default.createDirectory(
            at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: work) }
        let output = work.appending(path: "output")
        let descriptor = open(output.path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw GuestPackageTools.Problem.failed }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        let child = try spawn(executable, arguments: arguments, output: descriptor)
        let deadline = ContinuousClock.now + timeout
        var status: Int32 = 0
        while true {
            let result = waitpid(child, &status, WNOHANG)
            if result == child { break }
            if result == -1, errno != EINTR { throw GuestPackageTools.Problem.unverified }
            if Task.isCancelled || .now >= deadline {
                kill(-child, SIGTERM)
                Thread.sleep(forTimeInterval: 0.25)
                kill(-child, SIGKILL)
                while waitpid(child, &status, 0) < 0, errno == EINTR {}
                throw Task.isCancelled ? GuestPackageTools.Problem.canceled : .unverified
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        guard status == 0 else { throw GuestPackageTools.Problem.failed }
        try file.seek(toOffset: 0)
        let limit = 256 * 1024
        let data = try file.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw GuestPackageTools.Problem.unverified }
        return data
    }

    private static func spawn(_ executable: URL, arguments: [String], output: Int32) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        let failure = GuestPackageTools.Problem.failed
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw failure }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { throw failure }
        defer { posix_spawnattr_destroy(&attributes) }
        let flags = Int16(truncatingIfNeeded: POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)
        guard posix_spawnattr_setflags(&attributes, flags) == 0,
            posix_spawnattr_setpgroup(&attributes, 0) == 0,
            posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0,
            posix_spawn_file_actions_adddup2(&actions, output, STDOUT_FILENO) == 0,
            (executable.path == "/usr/sbin/softwareupdate"
                ? posix_spawn_file_actions_adddup2(&actions, output, STDERR_FILENO)
                : posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)) == 0
        else { throw failure }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var environment =
            [
                "HOME=\(home)", "PATH=/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL=C",
                "PIP_CONFIG_FILE=/dev/null", "PIP_REQUIRE_VIRTUALENV=1", "HOMEBREW_NO_AUTO_UPDATE=1",
                "HOMEBREW_NO_INSTALL_CLEANUP=1", "HOMEBREW_NO_ANALYTICS=1",
            ] + GuestHomebrewPackage.toolchainEnvironment
        if arguments.first == "upgrade" {
            environment.append("HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK=1")
        }
        var child: pid_t = 0
        let status = try GuestExecProcess.withArguments(environment) { variables in
            try GuestExecProcess.withArguments([executable.path] + arguments) { argv in
                posix_spawn(&child, executable.path, &actions, &attributes, argv, variables)
            }
        }
        guard status == 0 else { throw failure }
        return child
    }
}

@MainActor
@Observable
final class GuestInstallerController {
    var showingPicker = false
    private(set) var items: [GuestInstallerItem] = []
    private(set) var observations = GuestToolObservations()
    private(set) var busy = false
    private(set) var message: String?
    private(set) var problem: String?
    private(set) var pollProblem: String?
    private(set) var queue: GuestInstallationQueue?
    private(set) var packages: GuestPackageTools.Snapshot?
    @ObservationIgnored private var packageTask: Task<GuestPackageTools.Result, Never>?
    var runningPackage: Bool { packageTask != nil }
    private(set) var offers: [GuestCodexOffer] = []
    private(set) var editingQueue = false
    @ObservationIgnored private var polling = false
    @ObservationIgnored private var lastSession: GuestShutdown.Session?
    @ObservationIgnored private var choice: (session: GuestShutdown.Session, prompt: GuestPrompt)?
    @ObservationIgnored private var inventoryDue = true
    @ObservationIgnored private var watchers: [DispatchSourceFileSystemObject] = []
    @ObservationIgnored private var verifiedCodex: (version: String, file: GuestInstallerFile)?

    private var applicationFolders: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [URL(filePath: "/Applications"), home.appending(path: "Applications")]
    }

    func updateSession(_ session: GuestShutdown.Session?) {
        observations.updateSession(session)
        if let session, let choice, choice.session != session { choice.prompt.cancel() }
    }

    func refreshInventory() { inventoryDue = true }

    @discardableResult
    func check(
        _ tool: GuestDeveloperTool, session: GuestShutdown.Session?, requireRuntime: Bool = false
    ) async -> GuestToolInstallation {
        let request = observations.begin(tool, session: session)
        let status = await GuestToolInstallation.detect(tool, requireRuntime: requireRuntime)
        if let request, !Task.isCancelled { observations.finish(tool, request: request, status: status) }
        return status
    }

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
                    self?.refreshInventory()
                    guard let self else { return }
                    for watcher in self.watchers { watcher.cancel() }
                    self.watchers.removeAll()
                }
            }
            watcher.resume()
            watchers.append(watcher)
        }
    }

    private func publishInventory(
        session: GuestShutdown.Session, checkID: UUID? = nil, discoverSystem: Bool = false
    ) async {
        inventoryDue = false
        watchApplications()
        let directories = applicationFolders
        var statuses: [GuestDeveloperTool: GuestToolInstallation] = [:]
        for tool in GuestDeveloperTool.installationOrder {
            statuses[tool] = await check(tool, session: session, requireRuntime: checkID != nil)
        }
        let snapshot = await Task.detached(priority: .utility) {
            try? GuestPackageProcess.tools.snapshot()
        }.value
        packages = snapshot
        var applications: [GuestSoftwareInventory.Entry]?
        do {
            var entries = try await Task.detached(priority: .utility) {
                try GuestSoftwareInventory.applications(in: directories)
            }.value
            for tool in GuestDeveloperTool.installationOrder {
                let status = statuses[tool]
                guard status != .unavailable else { throw GuestDeveloperToolsError("Could not verify \(tool.title).") }
                guard case .installed(let version, let build, _) = status else { continue }
                let executable = GuestToolInstallation.codexExecutable.resolvingSymlinksInPath()
                let managed =
                    tool == .codex && verifiedCodex?.version == version
                    && (try? verifiedCodex?.file.checkedURL()) == executable
                if tool == .codex && !managed { verifiedCodex = nil }
                let entry = GuestSoftwareInventory.Entry(
                    id: tool.rawValue, name: tool.title, version: version, managed: managed ? true : nil, build: build)
                entries.append(entry)
            }
            applications = entries
        } catch {
            applications = nil
        }
        do {
            var check: GuestSoftwareInventory.Check?
            if let checkID, let evidence = GuestBoot.restartEvidence(), let system = evidence.guestSystem,
                evidence.guestBoot == session.guestBoot, evidence.consoleUser == session.user
            {
                check = .init(id: checkID, session: session, system: system)
                if discoverSystem { check?.systemOffers = await GuestPackageProcess.systemUpdateOffers() }
            }
            let report = GuestInstallerWire.Operation.inventory(applications, packages: snapshot, check: check)
            _ = try await GuestInstallerWire.send(report, session: session)
        } catch {
            _ = try? await GuestInstallerWire.send(.inventoryFailed, session: session)
        }
    }

    func poll(session: GuestShutdown.Session, show: @escaping @MainActor () -> Void) {
        guard !polling, !busy || runningPackage else { return }
        polling = true
        Task {
            defer { polling = false }
            if runningPackage {
                await refreshQueue(session)
                if queue?.running?.cancelRequested == true { packageTask?.cancel() }
                return
            }
            if showingPicker || queue?.running?.state == .downloading {
                await refreshQueue(session)
                if queue == nil { return }
            }
            let result: GuestInstallerWire.Reply
            do {
                result = try await GuestInstallerWire.send(.poll, session: session)
                pollProblem = nil
            } catch {
                lastSession = nil
                pollProblem = error.localizedDescription
                return
            }
            if lastSession != session {
                lastSession = session
                refreshInventory()
            }
            if case .refreshInventory = result { refreshInventory() }
            if case .checkInventory(let id) = result {
                await publishInventory(session: session, checkID: id)
                return
            }
            if case .checkSystemUpdates(let id) = result {
                await publishInventory(session: session, checkID: id, discoverSystem: true)
                return
            }
            if case .package(let work) = result {
                runPackage(work, session: session)
                return
            }
            if case .online(let job, let attempt, let tool) = result {
                await installOnline(tool, job: job, attempt: attempt, session: session)
                return
            }
            if !showingPicker { await refreshQueue(session) }
            if case .checkXcode(let job, let attempt, let check, let launchForSetup, let expected) = result {
                var observed = await GuestSetupXcode.checkFirstLaunch(expected: expected)
                if launchForSetup, case .xcode(_, _, false) = observed {
                    if NSWorkspace.shared.open(GuestSetupXcode.application) {
                        observed = await GuestSetupXcode.checkFirstLaunch(expected: expected)
                    } else {
                        observed = .unknown
                    }
                }
                if let expected, case .xcode(_, _, let ready) = observed {
                    observed = .signedXcode(expected, ready: ready)
                }
                _ = try? await GuestInstallerWire.send(
                    .checked(job: job, attempt: attempt, check: check, result: observed), session: session)
                inventoryDue = true
            }
            if case .check(let job, let attempt, let check, let target) = result {
                let observed = await observe(target)
                _ = try? await GuestInstallerWire.send(
                    .checked(job: job, attempt: attempt, check: check, result: observed), session: session)
                inventoryDue = true
            }
            if case .install(let id, let item) = result,
                item.isValid, !busy, !showingPicker || queue != nil
            {
                await install(item, session: session, request: id)
                if problem != nil { show() }
            }
            if inventoryDue, !busy { await publishInventory(session: session) }
        }
    }

    private func installOnline(
        _ tool: GuestDeveloperTool, job: UUID, attempt: UUID, session: GuestShutdown.Session
    ) async {
        guard tool.supportsOnlineInstallation, !busy, session.user == geteuid() else { return }
        busy = true
        defer {
            busy = false
            inventoryDue = true
        }
        let controller = GuestDeveloperToolsController()
        guard controller.receive(attempt, online: (job, tool)) else { return }
        while controller.report?.phase.isFinished != true {
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
        }
        let report = controller.report
        let result = report?.results.first { $0.tool == tool }
        let status = await check(tool, session: session)
        let outcome: GuestDeveloperToolsReport.Result
        if report?.phase == .complete, let version = result?.version, result?.failure == nil,
            case .installed(let actual, _, true) = status, actual == version
        {
            outcome = .init(tool: tool, version: actual)
        } else {
            let reason = result?.failure ?? report?.message ?? "Check installation in Guest before retrying."
            outcome = .init(tool: tool, failure: reason)
        }
        let operation = GuestInstallerWire.Operation.onlineResult(job: job, attempt: attempt, result: outcome)
        _ = try? await GuestInstallerWire.send(operation, session: session)
        await refreshQueue(session)
    }

    private func runPackage(_ work: GuestInstallerWire.PackageWork, session: GuestShutdown.Session) {
        guard !busy else { return }
        busy = true
        let task = Task.detached(priority: .utility) {
            GuestPackageProcess.tools.perform(
                work.request, install: work.check == nil, network: work.network, job: work.job,
                retry: work.retry, update: work.update)
        }
        packageTask = task
        Task {
            let result = await task.value
            _ = try? await GuestInstallerWire.send(
                .packageResult(job: work.job, attempt: work.attempt, check: work.check, result: result),
                session: session)
            packageTask = nil
            busy = false
            inventoryDue = true
            await refreshQueue(session)
        }
    }

    private func observe(_ target: GuestInstallationQueue.Target) async -> GuestInstallationQueue.Observation {
        if let tool = target.tool {
            switch await GuestToolInstallation.detect(tool) {
            case .installed(let version, _, true): return .installed(version)
            case .notDetected: return .absent
            default: return .unknown
            }
        }
        guard let id = target.bundleID else { return .unknown }
        let directories = applicationFolders
        let task = Task.detached(priority: .utility) {
            try GuestSoftwareInventory.applications(in: directories)
        }
        guard let apps = try? await task.value else { return .unknown }
        guard let app = apps.first(where: { $0.id == id }) else { return .absent }
        guard let version = app.version else { return .unknown }
        return .installed(version)
    }

    private func refreshQueue(_ session: GuestShutdown.Session) async {
        guard !editingQueue else { return }
        let revision = queue?.revision
        guard case .queue(let current) = try? await GuestInstallerWire.send(.queue, session: session),
            !editingQueue, queue?.revision == revision
        else { return }
        queue = current
    }

    func submitPackage(
        _ edit: GuestInstallationQueue.Edit, revision: UUID, session: GuestShutdown.Session
    ) async throws {
        guard !editingQueue, queue?.revision == revision else {
            throw GuestDeveloperToolsError("The queue changed. Refresh and try again.")
        }
        editingQueue = true
        defer { editingQueue = false }
        let operation = GuestInstallerWire.Operation.edit(edit, revision: revision)
        guard case .queue(let updated) = try await GuestInstallerWire.send(operation, session: session),
            updated.vm == queue?.vm, updated.revision != revision
        else { throw GuestDeveloperToolsError("Could not confirm this request. Check the queue before retrying.") }
        queue = updated
        problem = nil
    }

    func editQueue(_ edit: GuestInstallationQueue.Edit, session: GuestShutdown.Session, revision: UUID? = nil) async {
        guard let queue, !editingQueue, revision == nil || revision == queue.revision else {
            problem = "Refresh the installation queue and try again."
            return
        }
        editingQueue = true
        defer { editingQueue = false }
        do {
            let operation: GuestInstallerWire.Operation
            if case .downloadCodex(let offer, let latest, let after) = edit {
                operation = .downloadCodex(id: offer.id, latest: latest, after: after, revision: queue.revision)
            } else if case .approveDownload(let job, let offer) = edit {
                operation = .downloadCodex(
                    id: offer.id, latest: false, after: nil, revision: queue.revision, reapprove: job)
            } else {
                operation = .edit(edit, revision: queue.revision)
            }
            guard case .queue(let updated) = try await GuestInstallerWire.send(operation, session: session) else {
                throw GuestDeveloperToolsError("Could not update the installation queue.")
            }
            self.queue = updated
            problem = nil
            switch edit {
            case .add, .installXcode, .latestCodex, .downloadCodex, .installOnline, .replaceInstaller:
                showingPicker = false
            default: break
            }
        } catch {
            problem = error.localizedDescription
        }
    }

    func browseCodex(version: String?, session: GuestShutdown.Session) async {
        guard !editingQueue else { return }
        editingQueue = true
        defer { editingQueue = false }
        do {
            let response = try await GuestInstallerWire.send(.codexReleases(version: version), session: session)
            guard case .codexReleases(let releases) = response, releases.allSatisfy(\.isValid) else {
                throw GuestDeveloperToolsError("The Mac could not provide a matching Codex release.")
            }
            offers = releases
            problem = nil
        } catch {
            offers = []
            problem = error.localizedDescription
        }
    }

    func refresh(session: GuestShutdown.Session) async {
        guard !busy else {
            await refreshQueue(session)
            return
        }
        busy = true
        defer { busy = false }
        problem = nil
        await check(.codex, session: session)
        do {
            guard case .catalog(let entries) = try await GuestInstallerWire.send(.catalog, session: session),
                entries.allSatisfy(\.isValid)
            else { throw GuestDeveloperToolsError("Could not read the Mac installer library.") }
            items = entries
            offers = []
            await refreshQueue(session)
        } catch {
            items = []
            problem = error.localizedDescription
        }
    }

    private func install(_ item: GuestInstallerItem, session: GuestShutdown.Session, request: UUID) async {
        guard !busy else { return }
        busy = true
        defer {
            busy = false
            refreshInventory()
        }
        message = "Preparing installer…"
        problem = nil
        do {
            let operation = GuestInstallerWire.Operation.prepare(
                request: request, item: item.id)
            guard case .ready(let media) = try await GuestInstallerWire.send(operation, session: session),
                media.isValid, media.item == item
            else { throw GuestDeveloperToolsError("The selected installer changed. Refresh and choose again.") }
            message = "Installing \(item.product)…"
            if item.kind != .codex {
                try await installSoftware(media, request: request, session: session)
                return
            }
            if let update = media.update {
                let installed = await check(.codex, session: session)
                let executable = GuestToolInstallation.codexExecutable.resolvingSymlinksInPath()
                guard case .installed(let version, _, true) = installed, version == update.installed,
                    verifiedCodex?.version == version, (try? verifiedCodex?.file.checkedURL()) == executable
                else { throw GuestDeveloperToolsError("Codex changed. Check for updates again.") }
            }
            let version = try await Task.detached(priority: .userInitiated) {
                try await Self.installCodex(media, request: request, expectedVersion: item.version)
            }.value
            try await release(request, session: session)
            message = "Verifying installation…"
            let installed = await check(.codex, session: session)
            guard case .installed(let actual, _, true) = installed, actual == version, version == item.version
            else { throw GuestDeveloperToolsError("Could not verify the installed Codex CLI version.") }
            showingPicker = false
            _ = try await GuestInstallerWire.send(.finish(request: request, version: actual), session: session)
            let executable = GuestToolInstallation.codexExecutable.resolvingSymlinksInPath()
            if let file = try? GuestInstallerFile(executable) { verifiedCodex = (actual, file) }
            message = "Codex CLI \(actual) installed."
        } catch {
            try? await release(request, session: session)
            _ = try? await GuestInstallerWire.send(.finish(request: request, version: nil), session: session)
            message = nil
            problem = error.localizedDescription
        }
    }

    private func installSoftware(
        _ media: GuestInstallerWire.Media, request: UUID, session: GuestShutdown.Session
    ) async throws {
        let folder = try await Self.mountedFolder(media, request: request)
        if let tool = media.item.kind.tool {
            let manifest = folder.appending(path: GuestDeveloperToolsJob.filename)
            let deadline = ContinuousClock.now + .seconds(12)
            while !FileManager.default.fileExists(atPath: manifest.path), .now < deadline {
                try await Task.sleep(for: .milliseconds(250))
            }
            let job = try GuestDeveloperToolsJob.read(from: folder, id: request).job
            guard media.matches(job) else { throw GuestDeveloperToolsError("The selected installer changed.") }
            if let installed = job.resumeXcode {
                let observed = await GuestSetupXcode.checkFirstLaunch(expected: installed)
                guard case .xcode(let version, let build, let ready) = observed else {
                    throw GuestDeveloperToolsError("Check the signed Xcode build before finishing setup.")
                }
                if ready {
                    try await release(request, session: session)
                    let finished = GuestInstallerWire.Operation.finish(
                        request: request, version: version, build: build, xcodeBuild: installed)
                    _ = try await GuestInstallerWire.send(finished, session: session)
                    message = "Xcode \(version) (\(build)) is ready."
                    return
                }
            }
            let controller = GuestDeveloperToolsController()
            var awaitingApproval = job.needsAdministrator
            var preparingXcode = tool == .xcode && job.resumeXcode == nil
            if awaitingApproval {
                let attention = GuestInstallerWire.Operation.attention(
                    request: request, preparingXcode: preparingXcode ? true : nil)
                guard job.nativeSession == session,
                    case .accepted = try await GuestInstallerWire.send(attention, session: session)
                else { throw GuestDeveloperToolsError("Update Guest and review this installer again in Manager.") }
                if tool == .xcode { await refreshQueue(session) }
            }
            guard controller.receive(request) else {
                throw GuestDeveloperToolsError("The installer is unavailable.")
            }
            var reportedStep: GuestXcodeSetup.Step?
            var deliveryFailures = 0
            while controller.report?.phase.isFinished != true {
                if deliveryFailures >= 3 {
                    // A lost progress reply does not end the native worker or its approval.
                    try await Task.sleep(for: .milliseconds(250))
                    continue
                }
                if awaitingApproval, controller.elevated {
                    let continuing = GuestInstallerWire.Operation.continuing(request: request)
                    if case .accepted = try? await GuestInstallerWire.send(continuing, session: session) {
                        awaitingApproval = false
                        deliveryFailures = 0
                        if tool == .xcode { await refreshQueue(session) }
                    } else {
                        deliveryFailures += 1
                    }
                } else if preparingXcode, controller.report?.phase == .approval {
                    let approval = GuestInstallerWire.Operation.attention(request: request, preparingXcode: false)
                    if case .accepted = try? await GuestInstallerWire.send(approval, session: session) {
                        preparingXcode = false
                        deliveryFailures = 0
                        await refreshQueue(session)
                    } else {
                        deliveryFailures += 1
                    }
                }
                if !awaitingApproval, let step = controller.report?.xcodeStep, step != reportedStep,
                    let build = controller.report?.results.first(where: { $0.tool == .xcode })?.xcodeBuild
                {
                    let update = GuestInstallerWire.Operation.xcodeInstalled(request: request, build: build, step: step)
                    if case .accepted = try? await GuestInstallerWire.send(update, session: session) {
                        reportedStep = step
                        deliveryFailures = 0
                        await refreshQueue(session)
                    } else {
                        deliveryFailures += 1
                    }
                }
                try await Task.sleep(for: .milliseconds(250))
            }
            try await release(request, session: session)
            if let result = controller.report?.results.first(where: { $0.tool == .xcode }),
                controller.report?.phase != .complete,
                job.xcodeAgreement != nil || job.resumeXcode != nil
            {
                let failure = result.failure ?? "Check Xcode first launch in Guest before continuing."
                let finished = GuestInstallerWire.Operation.finish(
                    request: request, version: nil, xcodeBuild: result.xcodeBuild, setupProblem: failure)
                _ = try await GuestInstallerWire.send(finished, session: session)
                problem = failure
                return
            }
            guard let report = controller.report, report.phase == .complete, report.message == nil,
                let result = report.results.first(where: { $0.tool == tool }),
                let version = result.version, result.failure == nil
            else { throw GuestDeveloperToolsError("Check the installer result in Guest.") }
            let status = await check(tool, session: session, requireRuntime: true)
            guard case .installed(let actual, _, _) = status, actual == version else {
                throw GuestDeveloperToolsError("Could not verify the installed tool.")
            }
            let finished = GuestInstallerWire.Operation.finish(
                request: request, version: actual, needsFirstLaunch: result.needsFirstLaunch == true,
                build: result.build, xcodeBuild: result.xcodeBuild)
            _ = try await GuestInstallerWire.send(finished, session: session)
            message = result.needsFirstLaunch == true ? "Open Xcode to finish setup." : "\(tool.title) installed."
            showingPicker = false
            return
        }
        let work = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(
            at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: work) }
        let installer = GuestSoftwareInstallation(work: work, media: media)
        let local = try await Task.detached { try installer.copyFromShare(folder) }.value
        try await release(request, session: session)
        if media.item.kind == .pkg || media.item.kind == .manual {
            try installer.openManually(local)
            let handoff = GuestInstallerWire.Operation.finish(request: request, version: nil, manual: true)
            _ = try await GuestInstallerWire.send(handoff, session: session)
            message = "Finish installation in Guest. The result has not been verified."
        } else {
            let apps = try await Task.detached { try installer.findApplications(in: local) }.value
            let app = try await chooseApplication(apps, media: media, request: request, session: session)
            let version = try await Task.detached { try installer.installApp(app) }.value
            let result = GuestInstallerWire.Operation.finish(request: request, version: version, verified: true)
            guard case .accepted = try await GuestInstallerWire.send(result, session: session)
            else { throw GuestDeveloperToolsError("Check the installed application in Guest before retrying.") }
            message = "\(app.deletingPathExtension().lastPathComponent) installed."
        }
        showingPicker = false
    }

    private func chooseApplication(
        _ apps: [URL], media: GuestInstallerWire.Media, request: UUID, session: GuestShutdown.Session
    ) async throws -> URL {
        if apps.count == 1, let app = apps.first { return app }
        guard !apps.isEmpty else { throw GuestDeveloperToolsError("No application was found in this installer.") }
        guard case .accepted = try await GuestInstallerWire.send(.attention(request: request), session: session)
        else { throw GuestDeveloperToolsError("The installer request ended.") }
        let picker = NSPopUpButton(frame: .init(x: 0, y: 0, width: 310, height: 26))
        picker.addItems(withTitles: apps.enumerated().map { "\($0.offset + 1). \($0.element.lastPathComponent)" })
        let prompt = GuestPrompt(
            title: "Choose an application", detail: "Choose an application from \(media.item.name).",
            action: "Install", accessory: picker)
        choice = (session, prompt)
        defer { choice = nil }
        guard await prompt.present(), apps.indices.contains(picker.indexOfSelectedItem)
        else { throw GuestDeveloperToolsError("Installation canceled.") }
        try Task.checkCancellation()
        guard case .accepted = try await GuestInstallerWire.send(.continuing(request: request), session: session)
        else { throw GuestDeveloperToolsError("The installer request ended.") }
        try Task.checkCancellation()
        return apps[picker.indexOfSelectedItem]
    }

    private func release(_ request: UUID, session: GuestShutdown.Session) async throws {
        guard case .accepted = try await GuestInstallerWire.send(.release(request: request), session: session)
        else { throw GuestDeveloperToolsError("Could not release the installer.") }
    }

    private nonisolated static func mountedFolder(
        _ media: GuestInstallerWire.Media, request: UUID
    ) async throws -> URL {
        let folder = GuestInstallerWire.directory.appending(path: request.uuidString)
        let deadline = ContinuousClock.now + .seconds(12)
        let file = media.resumeXcode == nil ? media.fileName : GuestDeveloperToolsJob.filename
        while !FileManager.default.fileExists(atPath: folder.appending(path: file).path),
            .now < deadline
        {
            try await Task.sleep(for: .milliseconds(250))
        }
        try GuestDeveloperToolsJob.verifyInstallerMount(at: folder)
        return folder
    }

    private nonisolated static func installCodex(
        _ media: GuestInstallerWire.Media, request: UUID, expectedVersion: String?
    ) async throws -> String {
        let folder = try await mountedFolder(media, request: request)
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
    private(set) var elevated = false
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var waitingForManifest: (id: UUID, deadline: ContinuousClock.Instant)?

    func receive(_ id: UUID, online: (UUID, GuestDeveloperTool)? = nil) -> Bool {
        guard report?.jobID != id, work == nil, GuestInstall.isInstalled else { return false }
        let result = GuestDeveloperToolsWorker.resultFile(id)
        if let saved = Self.readReport(result, id: id, owner: geteuid()) {
            report = saved
            if saved.phase.isFinished { return false }
            startMonitor(id: id, process: nil, timeout: .seconds(6700))
            return true
        }
        let share = GuestDeveloperToolsWorker.installerShare(for: id)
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
            if let online {
                guard job.matchesOnline(job: online.0, tool: online.1) else {
                    throw GuestDeveloperToolsError("The online installation request changed.")
                }
            } else if job.onlineJobID != nil {
                throw GuestDeveloperToolsError("Use the approved online installation request.")
            }
            if job.needsNetwork { timeout = .seconds(6700) }
            let needsApproval = job.needsAdministrator
            let firstUserTool = job.requestedOnlineTools.first
            let preparingXcode = job.media.contains { $0.tool == .xcode }
            let initial = GuestDeveloperToolsReport(
                jobID: id, phase: needsApproval && !preparingXcode ? .approval : .installing,
                currentTool: preparingXcode ? .xcode : (needsApproval ? nil : firstUserTool),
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
        process.arguments = [GuestDeveloperToolsWorker.managedArgument, id.uuidString]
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
            if let current = Self.readReport(progress, id: id, owner: 0) {
                elevated = true
                report = current
            }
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
