import Darwin
import Foundation
import Virtualization

struct VMInstallerStorage: Sendable {
    let catalog: VMInstallerLibrary
    let session: URL

    var setup: URL { session.appending(path: "setup", directoryHint: .isDirectory) }
    private var installers: URL { setup.appending(path: "installers", directoryHint: .isDirectory) }

    func prepare() throws {
        let files = FileManager.default
        try files.createDirectory(at: installers, withIntermediateDirectories: true)
        guard let resources = Bundle.main.resourceURL else { throw AgentVMError("AgentVM Setup is missing.") }
        let app = resources.appending(path: "AgentVM Setup/AgentVM-Guest.app")
        let copy = setup.appending(path: app.lastPathComponent)
        try files.copyItem(at: app, to: copy)
        guard let signed = GuestBuild.signed(at: app), signed == GuestBuild.signed(at: copy) else {
            throw AgentVMError("Could not verify the Guest in AgentVM Setup.")
        }
    }

    func stage(
        _ item: String, request: UUID, job: GuestInstallationQueue.Job? = nil
    ) throws -> GuestInstallerWire.Media {
        let files = FileManager.default
        let work = session.appending(path: "staging-\(request.uuidString)")
        try files.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: work) }
        let media: GuestInstallerWire.Media
        if let job, let installed = job.resumeXcode {
            guard let selected = job.media, selected.kind == .xcode, selected.id == item,
                job.xcodeAgreement == item, job.attempt == request, installed.isValid
            else { throw AgentVMError("Choose the installed Xcode again.") }
            let manifest = GuestDeveloperToolsJob(
                id: request, media: [], resumeXcode: installed, nativeSession: job.session)
            try catalog.library.write(manifest, to: work.appending(path: GuestDeveloperToolsJob.filename))
            media = .init(item: selected, digest: item, fileName: "Xcode.app", resumeXcode: installed)
        } else {
            media = try catalog.stage(
                item, at: work, request: request, xcodeAgreement: job?.xcodeAgreement, nativeSession: job?.session,
                expectedName: job?.media?.name)
        }
        try publish(work, request: request)
        return media
    }

    func stageOnline(_ job: GuestInstallationQueue.Job) throws {
        guard let tool = job.onlineTool, let attempt = job.attempt, job.state == .running,
            job.media == nil, job.target.tool == tool, tool.supportsOnlineInstallation
        else { throw AgentVMError("The approved online installation changed.") }
        let work = session.appending(path: "staging-\(attempt.uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: work) }
        let manifest = GuestDeveloperToolsJob(id: attempt, media: [], onlineTools: [tool], onlineJobID: job.id)
        try catalog.library.write(manifest, to: work.appending(path: GuestDeveloperToolsJob.filename))
        try publish(work, request: attempt)
    }

    private func publish(_ work: URL, request: UUID) throws {
        try Task.checkCancellation()
        let target = installers.appending(path: request.uuidString)
        guard renamex_np(work.path, target.path, UInt32(RENAME_EXCL)) == 0 else {
            throw AgentVMError("Could not publish the selected installer.")
        }
    }

    func release(_ id: UUID) throws {
        do {
            try FileManager.default.removeItem(at: installers.appending(path: id.uuidString))
        } catch CocoaError.fileNoSuchFile {
            return
        }
    }
}

@MainActor
final class VMInstallerService: NSObject, @preconcurrency VZVirtioSocketListenerDelegate {
    private typealias Wire = GuestInstallerWire
    private let listener = VZVirtioSocketListener()
    private let storage: VMInstallerStorage
    private let current: () -> GuestShutdown.Session?
    private let report: (GuestInstallerWire.Progress) -> Void
    private let clearProgress: (UUID) -> Void
    private let inventoryStatus: (String?) -> Void
    private var active: (session: GuestShutdown.Session, progress: GuestInstallerWire.Progress)?
    private var worker: Task<GuestInstallerWire.Media, Error>?
    private var deadline: ContinuousClock.Instant?
    private var stopping = false
    private var connections = 0
    private var pending: GuestInstallerItem?
    private var nativeManifest: (id: UUID, digest: String)?
    private var installerLease: VMFileLock?
    private var refreshInventory = false
    private var review: (id: UUID, session: GuestShutdown.Session, approved: Bool)?
    private var issuedCheck: (id: UUID, session: GuestShutdown.Session)?
    private struct Preflight {
        let revision: UUID
        let session: GuestShutdown.Session
        let id = UUID()
        var approved: Bool?
    }
    private var preflight: Preflight?
    private let queue: VMInstallationQueueStore?
    private let boot: UUID?
    private let queueSupported: () -> Bool

    private let xcodeSetupSupported: () -> Bool
    private let packagesSupported: () -> Bool
    private let updatesSupported: () -> Bool
    private let homebrewSearchSupported: () -> Bool
    private let homebrew: VMHomebrewCatalog
    private let onlineToolsSupported: () -> Bool
    private let networkConnected: () -> Bool
    private let workerAvailable: () -> Bool
    private let packageAttention: ([GuestInstallationQueue.Job]) -> Void
    private var guestAttempt: (id: UUID, session: GuestShutdown.Session)?
    private var needsRecovery = false
    private var offers: [GuestCodexOffer] = []
    private var offerSession: GuestShutdown.Session?
    private var downloadTask: Task<Void, Never>?
    private var downloadingSession: GuestShutdown.Session?
    private let releases: (String?) async throws -> [GuestCodexOffer]
    private let download: VMCodexDownload
    private let shutdown: () -> Void
    private let firstLaunch: (UUID?) -> Void

    var busy: Bool { active?.progress.busy == true || downloadTask != nil || guestAttempt != nil }

    func requestInventory(session: GuestShutdown.Session, check: UUID? = nil) -> Bool {
        guard !stopping, current() == session else { return false }
        if let check {
            guard updatesSupported() else { return false }
            if issuedCheck?.id == check || review?.id == check { return false }
            review = (check, session, false)
        } else {
            refreshInventory = true
        }
        return true
    }

    private func finishCheck(session: GuestShutdown.Session, inventory: GuestSoftwareInventory? = nil) {
        guard let issued = issuedCheck, issued.session == session else { return }
        issuedCheck = nil
        let valid = inventory?.check?.id == issued.id && inventory?.complete == true
        if preflight?.id == issued.id { preflight?.approved = valid }
        if review?.id == issued.id {
            if valid {
                review?.approved = true
            } else {
                review = nil
            }
        }
    }

    func enqueueUpdates(
        _ updates: [GuestSoftwareUpdate], session: GuestShutdown.Session, check: UUID, revision: UUID
    ) throws {
        let directory = storage.session.deletingLastPathComponent()
        guard !stopping, !busy, queueSupported(), updatesSupported(), current() == session, let queue,
            review?.id == check, review?.session == session, review?.approved == true,
            let inventory = GuestSoftwareInventory.read(from: directory),
            inventory.check?.id == check, inventory.check?.session == session,
            (packagesSupported() && networkConnected()) || !updates.contains(where: \.needsNetwork)
        else { throw AgentVMError("The review expired. Check for updates again.") }
        for update in updates {
            if case .formula(let request, let version) = update.source {
                let catalog = try homebrew.read()
                guard catalog.fresh, catalog.entries.contains(where: { $0.request == request && $0.version == version })
                else { throw AgentVMError("The Homebrew offer changed. Check for updates again.") }
            }
        }
        review = nil
        let updated = try queue.update {
            try $0.enqueueUpdates(updates, inventory: inventory, revision: revision)
            return $0
        }
        updateAttention(updated)
    }

    init(
        storage: VMInstallerStorage, current: @escaping () -> GuestShutdown.Session?,
        queue: VMInstallationQueueStore? = nil, boot: UUID? = nil,
        queueSupported: @escaping () -> Bool = { true },

        xcodeSetupSupported: @escaping () -> Bool = { false },
        packagesSupported: @escaping () -> Bool = { false },
        updatesSupported: @escaping () -> Bool = { false },
        homebrewSearchSupported: @escaping () -> Bool = { false },
        onlineToolsSupported: @escaping () -> Bool = { false },
        networkConnected: @escaping () -> Bool = { false },
        workerAvailable: @escaping () -> Bool = { true },
        packageAttention: @escaping ([GuestInstallationQueue.Job]) -> Void = { _ in },
        releases: @escaping (String?) async throws -> [GuestCodexOffer] = VMCodexReleases.fetch,
        download: VMCodexDownload? = nil,
        shutdown: @escaping () -> Void = {},
        firstLaunch: @escaping (UUID?) -> Void = { _ in },
        report: @escaping (GuestInstallerWire.Progress) -> Void,
        clearProgress: @escaping (UUID) -> Void = { _ in },
        inventoryStatus: @escaping (String?) -> Void = { _ in }
    ) {
        self.storage = storage
        var provider = releases
        var transfer = download ?? VMCodexDownload(catalog: storage.catalog)
        #if DEBUG
            let library = storage.catalog.library
            let fixture = library.root.appending(path: ".codex-download-proof")
            if AgentVMEntry.permitsInstallerDownloadProof(in: library),
                FileManager.default.fileExists(atPath: fixture.path)
            {
                provider = { version in
                    let offer = try library.read(GuestCodexOffer.self, from: fixture)
                    guard offer.isValid, version == nil || version == offer.version else {
                        throw AgentVMError("This release is unavailable in the proof catalog.")
                    }
                    return [offer]
                }
                transfer.transfer = { _, destination, _, _ in
                    let file = library.root.appending(path: GuestCodexReleaseArchive.filename)
                    try FileManager.default.copyItem(at: file, to: destination)
                    try Data().write(to: library.root.appending(path: "download-\(UUID())"))
                }
            }
        #endif
        self.releases = provider
        self.download = transfer
        self.queue = queue
        self.boot = boot
        self.queueSupported = queueSupported

        self.xcodeSetupSupported = xcodeSetupSupported
        self.packagesSupported = packagesSupported
        self.updatesSupported = updatesSupported
        self.homebrewSearchSupported = homebrewSearchSupported
        self.homebrew = VMHomebrewCatalog(library: storage.catalog.library)
        self.onlineToolsSupported = onlineToolsSupported
        self.networkConnected = networkConnected
        self.workerAvailable = workerAvailable
        self.packageAttention = packageAttention
        self.shutdown = shutdown
        self.firstLaunch = firstLaunch
        self.current = current
        self.report = report
        self.clearProgress = clearProgress
        self.inventoryStatus = inventoryStatus
        super.init()
    }

    func listen(on device: VZVirtioSocketDevice) {
        listener.delegate = self
        device.setSocketListener(listener, forPort: Wire.port)
    }

    func stop() async {
        stopping = true
        downloadTask?.cancel()
        await downloadTask?.value
        worker?.cancel()
        _ = await worker?.result
        if let active { try? storage.release(active.progress.request) }
        if let guestAttempt { try? storage.release(guestAttempt.id) }
        installerLease = nil
    }

    func observe(_ session: GuestShutdown.Session?, at now: ContinuousClock.Instant = .now) {
        if session != issuedCheck?.session { issuedCheck = nil }
        if session != review?.session { review = nil }
        if session != preflight?.session { preflight = nil }
        if let session, let guestAttempt, guestAttempt.session != session {
            try? storage.release(guestAttempt.id)
            self.guestAttempt = nil
        }
        if let session, session != downloadingSession { downloadTask?.cancel() }
        if let session, session != offerSession {
            offers = []
            offerSession = nil
        }
        guard let active, active.progress.busy else { return }
        if let session, session != active.session {
            abandon(active.progress.request)
        } else if let deadline, now >= deadline {
            abandon(active.progress.request)
        }
    }

    func editQueue(
        _ edit: GuestInstallationQueue.Edit, revision: UUID, session: GuestShutdown.Session
    ) throws -> GuestInstallationQueue {
        guard let queue, queueSupported(), !stopping, current() == session else {
            throw AgentVMError("Reconnect Guest to change the installation queue.")
        }

        switch edit {
        case .installXcode, .finishXcode:
            guard xcodeSetupSupported() else { throw AgentVMError("Update Guest before installing Xcode.") }
        case .replaceInstaller(_, let item) where item.kind == .xcode:
            guard xcodeSetupSupported() else { throw AgentVMError("Update Guest before installing Xcode.") }
        default: break
        }
        guard !edit.addsPackage || packagesSupported() else {
            throw AgentVMError("Update Guest to install packages.")
        }
        guard !edit.addsOnlineTool || onlineToolsSupported() else {
            throw AgentVMError("Update Guest to install tools online.")
        }
        if case .addPackage(let request, _) = edit, request.identity.ecosystem == .homebrew {
            guard homebrewSearchSupported() else {
                throw AgentVMError("Choose Update Guest… in Manager to search Homebrew.")
            }
            try homebrew.validate(request)
        }
        let updated = try queue.update { state in
            if !homebrewSearchSupported() {
                let cask: Bool
                switch edit {
                case .addPackage(let request, _): cask = request.identity.kind == .cask
                case .retry(let id), .retryUnverified(let id), .check(let id):
                    cask = state.jobs.first { $0.id == id }?.package?.identity.kind == .cask
                default: cask = false
                }
                if cask { throw AgentVMError("Choose Update Guest… in Manager to install Homebrew casks.") }
            }
            try state.edit(edit, revision: revision)
            if state.running?.state != .downloading { downloadTask?.cancel() }
            return state
        }
        updateAttention(updated)
        return updated
    }

    private func updateAttention(_ state: GuestInstallationQueue) {
        reconcileXcodeProgress(state)
        firstLaunch(state.firstLaunchJob?.id)
        let blocked = workerAvailable() ? nil : state.installerJob(connected: networkConnected())
        let notices = state.jobs.filter {
            $0.id == blocked
                || ($0.package?.identity.kind == .cask && !homebrewSearchSupported()
                    && ($0.state == .waiting || $0.state == .checking || $0.state == .running))
                || $0.state == .awaitingApproval
                || ($0.update != nil || $0.package != nil || $0.onlineTool != nil)
                    && ($0.state == .failed || $0.state == .interrupted)
                || ($0.onlineTool != nil && $0.state == .running && $0.onlineTool != .codex)
        }
        packageAttention(notices)
    }

    private func reconcileXcodeProgress(_ state: GuestInstallationQueue) {
        guard let active, !active.progress.busy,
            active.progress.xcodeBuild != nil || active.progress.needsFirstLaunch == true
        else { return }
        let request = active.progress.request
        guard let job = state.jobs.first(where: { $0.progress?.request == request }),
            job.dismissed != true, job.superseded != true, let progress = job.progress
        else {
            self.active = nil
            clearProgress(request)
            return
        }
        if progress != active.progress {
            self.active = (active.session, progress)
            report(progress)
        }
    }

    @discardableResult
    private func publish(_ progress: Wire.Progress) -> Bool {
        if let queue, let active, active.progress.request == progress.request {
            do {
                try queue.update { $0.record(progress, session: active.session) }
            } catch {
                NSLog("Could not save the installation result: %@", error.localizedDescription)
                if !progress.busy {
                    needsRecovery = true
                    var failed = progress
                    failed.phase = .failed
                    report(failed)
                }
                return false
            }
        }
        report(progress)
        return true
    }

    private func poll(_ session: GuestShutdown.Session) async throws -> Wire.Reply {
        if let pending, let active, active.session == session, active.progress.phase == .waiting {
            return .install(request: active.progress.request, item: pending)
        }
        guard active?.progress.busy != true, downloadTask == nil, worker == nil, queueSupported(),
            let queue, let boot
        else { return .accepted }
        var state = try queue.read()
        updateAttention(state)

        let connected = networkConnected()
        var next = state.next(connected: connected, workerAvailable: workerAvailable())
        let candidate = state.running ?? state.awaitingApproval ?? next
        if candidate?.update != nil, !updatesSupported() {
            return .failed("Choose Update Guest… in Manager to continue this update.")
        }
        if candidate?.onlineTool != nil, !onlineToolsSupported() {
            return .failed("Update Guest to continue this online installation.")
        }
        if !xcodeSetupSupported(), candidate?.xcodeAgreement != nil || candidate?.expectedXcode != nil {
            return .failed("Update Guest to continue the queued Xcode installation.")
        }
        if candidate?.package != nil {
            guard packagesSupported() else { return .accepted }
        }
        let awaiting = state.awaitingApproval
        if let next, let user = next.updateUser, user != session.user {
            let updated = try queue.update {
                guard $0.revision == state.revision else { return $0 }
                $0.failSelection(next, message: "Sign in to the original Guest account to continue this update.")
                return $0
            }
            updateAttention(updated)
            return .accepted
        }
        if let awaiting, awaiting.lastUpdateCheck == session.guestBoot { return .accepted }
        if let selected = awaiting ?? next, let update = selected.update {
            if preflight?.revision != state.revision || preflight?.session != session {
                preflight = .init(revision: state.revision, session: session)
            }
            guard let challenge = preflight else { return .accepted }
            if challenge.approved == nil {
                issuedCheck = (challenge.id, session)
                return .checkInventory(challenge.id)
            }
            preflight = nil
            let report = GuestSoftwareInventory.read(from: storage.session.deletingLastPathComponent())
            let inventory = report.flatMap {
                challenge.approved == true && $0.complete && $0.check?.id == challenge.id
                    && $0.check?.session == session ? $0 : nil
            }
            if awaiting != nil {
                let updated = try queue.update {
                    guard $0.revision == state.revision else { return $0 }
                    try $0.verifyGuidedUpdate(session: session, inventory: inventory)
                    return $0
                }
                updateAttention(updated)
                return .accepted
            }
            guard let inventory, update.matches(inventory)
            else {
                let updated = try queue.update { latest in
                    guard latest.revision == state.revision else { return latest }
                    latest.failSelection(selected, message: "Installed software changed or is unverified. Check again.")
                    return latest
                }
                updateAttention(updated)
                return .accepted
            }
            if update.instructions != nil {
                let updated = try queue.update {
                    guard $0.revision == state.revision else { return $0 }
                    try $0.beginGuidedUpdate(selected, session: session)
                    return $0
                }
                updateAttention(updated)
                return .accepted
            }
        }
        if let next, next.offer != nil, next.media == nil {
            downloadingSession = session
            downloadTask = Task { [weak self] in
                guard let self else { return }
                defer {
                    downloadTask = nil
                    downloadingSession = nil
                }
                await downloadPackage(next, revision: state.revision, boot: boot, session: session, store: queue)
            }
            return .accepted
        }
        if next?.latestCompatible == true, next?.media == nil {
            let selection = await Task.detached(priority: .utility) { [storage] in
                try? VMInstallerLibrary.latestCodex(in: storage.catalog.catalog())
            }.value
            guard !stopping, !busy, worker == nil, current() == session, queueSupported() else { return .accepted }
            state = try queue.update {
                try $0.resolveLatest(
                    selection, revision: state.revision, connected: networkConnected(),
                    workerAvailable: workerAvailable())
                return $0
            }
            next = state.next(connected: connected, workerAvailable: workerAvailable())
            if next?.update != nil { return .accepted }
        }
        if try queue.update({ $0.takeShutdown(boot: boot, session: session) }) {
            shutdown()
            return .accepted
        }
        // Guest only polls when idle. A second poll after dispatch means the receipt was lost.
        let recovering =
            needsRecovery || state.running?.state == .downloading
            || (state.running?.package != nil && state.running?.state == .running)
            || (state.running?.onlineTool != nil && state.running?.state == .running)
        let claimed = try queue.update {
            guard $0.revision == state.revision,
                $0.next(connected: networkConnected(), workerAvailable: workerAvailable())?.id == next?.id
            else { return nil as GuestInstallationQueue.Job? }
            let selected = $0.claim(
                boot: boot, session: session, recovering: recovering, connected: networkConnected(),
                workerAvailable: workerAvailable())
            if selected?.package?.identity.kind == .cask, !homebrewSearchSupported() {
                updateAttention($0)
                throw AgentVMError("Choose Update Guest… in Manager to continue this Homebrew cask.")
            }
            return selected
        }
        guard let job = claimed, let attempt = job.attempt else { return .accepted }
        needsRecovery = false
        if let package = job.package {
            guestAttempt = (attempt, session)
            return .package(
                .init(
                    job: job.id, attempt: attempt, check: job.check, request: package,
                    network: networkConnected(), retry: job.packageRetry == true, update: job.update))
        }
        if let tool = job.onlineTool {
            if job.state == .checking {
                try storage.release(attempt)
                guestAttempt = nil
                updateAttention(try queue.read())
            } else {
                do {
                    try storage.stageOnline(job)
                } catch {
                    try queue.update {
                        try $0.finishOnline(
                            job: job.id, attempt: attempt, session: session,
                            result: .init(tool: tool, failure: "Could not prepare the online installation."))
                    }
                    updateAttention(try queue.read())
                    return .failed("Could not prepare the online installation.")
                }
                guestAttempt = (attempt, session)
                updateAttention(try queue.read())
                return .online(job: job.id, attempt: attempt, tool: tool)
            }
        }
        if job.state == .checking, let check = job.check {
            if job.firstLaunchCheck || job.xcodeAgreement != nil {
                return .checkXcode(
                    job: job.id, attempt: attempt, check: check, launchForSetup: job.launchForSetup == true,
                    expected: job.expectedXcode)
            }
            return .check(job: job.id, attempt: attempt, check: check, target: job.target)
        }
        guard let item = job.media else { throw AgentVMError("This job has no installer.") }
        if job.resumeXcode == nil { installerLease = try storage.catalog.lease(item.id) }
        let progress = Wire.Progress(request: attempt, item: item.id, phase: .waiting)
        active = (session, progress)
        pending = item
        deadline = .now + .seconds(30)
        publish(progress)
        return .install(request: attempt, item: item)
    }

    private func downloadPackage(
        _ job: GuestInstallationQueue.Job, revision: UUID, boot: UUID, session: GuestShutdown.Session,
        store: VMInstallationQueueStore
    ) async {
        guard let approved = job.offer else { return }
        var claimed: GuestInstallationQueue.Job?
        do {
            let offer: GuestCodexOffer
            if job.downloadPinned == true {
                offer = approved
            } else {
                guard let latest = try await releases(nil).first else {
                    throw AgentVMError("The latest Codex release is unavailable. Retry or import an installer.")
                }
                offer = latest
            }
            try Task.checkCancellation()
            guard current() == session, queueSupported(), !stopping else { return }
            if job.downloadPinned != true, offer.bytes > approved.bytes {
                try store.update { state in
                    guard state.revision == revision else { return }
                    state.failSelection(
                        job, message: "Package is larger. Check Releases and approve the new size.",
                        needsApproval: true)
                }
                return
            }
            let request = try store.update {
                try $0.beginDownload(
                    offer, revision: revision, boot: boot, session: session, connected: networkConnected(),
                    workerAvailable: workerAvailable())
            }
            claimed = request
            let item = try await download.fetch(offer) { _ in }
            try Task.checkCancellation()
            guard current() == session, queueSupported(), !stopping else {
                throw AgentVMError("The Guest session ended. Retry this version when Guest reconnects.")
            }
            try store.update { $0.finishDownload(request, item: item, error: nil) }
        } catch {
            let message =
                error is CancellationError
                ? "Download interrupted. Retry the selected version." : error.localizedDescription
            try? store.update { state in
                if let claimed {
                    state.finishDownload(claimed, item: nil, error: message)
                } else if state.revision == revision {
                    state.failSelection(job, message: message)
                }
            }
        }
    }

    func abandon(_ id: UUID, mediaFailure: GuestInstallerWire.Progress.MediaFailure? = nil) {
        guard var active, active.progress.request == id, active.progress.busy else { return }
        worker?.cancel()
        pending = nil
        nativeManifest = nil
        try? storage.release(id)
        installerLease = nil
        active.progress.phase = .failed
        active.progress.mediaFailure = mediaFailure
        self.active = active
        deadline = nil
        publish(active.progress)
    }

    func listener(
        _ listener: VZVirtioSocketListener, shouldAcceptNewConnection connection: VZVirtioSocketConnection,
        from socketDevice: VZVirtioSocketDevice
    ) -> Bool {
        guard !stopping, connections < 4 else { return false }
        let descriptor = fcntl(connection.fileDescriptor, F_DUPFD_CLOEXEC, 3)
        guard descriptor >= 0 else { return false }
        connections += 1
        Task {
            defer {
                connections -= 1
                close(descriptor)
                connection.close()
            }
            let request = await GuestSocketIO.perform {
                guard GuestSocketIO.prepare(descriptor) else { return nil as Wire.Request? }
                return GuestSocketIO.readMessage(
                    Wire.Request.self, on: descriptor, deadline: .now + .seconds(3), limit: Wire.responseLimit)
            }
            guard let request, !stopping else { return }
            let reply = await handle(request)
            let delivered = await GuestSocketIO.perform {
                GuestSocketIO.writeMessage(
                    reply, on: descriptor, deadline: .now + .seconds(3), limit: Wire.responseLimit)
            }
            if !delivered, case .prepare(let id, _) = request.operation, case .ready = reply {
                abandon(id)
            }
        }
        return true
    }

    func handle(_ request: GuestInstallerWire.Request) async -> GuestInstallerWire.Reply {
        guard !stopping else { return .failed("This VM is shutting down.") }
        if case .release(let id) = request.operation, let active,
            active.session == request.session, active.progress.request == id
        {
            if active.progress.phase == .preparing || active.progress.phase == .waiting {
                abandon(id)
                return .accepted
            }
        } else if case .finish = request.operation, active?.session == request.session {
            // The original session can finish during a brief status gap.
        } else if request.session != current() {
            return .failed("Reconnect AgentVM-Guest and try again.")
        }
        do {
            switch request.operation {
            case .codexReleases(let version):
                guard queueSupported() else { return .failed("Update Guest to browse downloadable versions.") }
                let results = try await releases(version)
                guard request.session == current(), !stopping, results.allSatisfy(\.isValid) else {
                    return .failed("The Guest session ended.")
                }
                offers = results
                offerSession = request.session
                return .codexReleases(results)
            case .downloadCodex(let id, let latest, let after, let revision, let reapprove):
                guard offerSession == request.session, let offer = offers.first(where: { $0.id == id }),
                    !latest || offer == offers.first
                else {
                    return .failed("Refresh the available Codex versions before downloading.")
                }
                let edit: GuestInstallationQueue.Edit
                if let reapprove {
                    edit = .approveDownload(reapprove, offer)
                } else {
                    edit = .downloadCodex(offer, latest: latest, after: after)
                }
                return .queue(try editQueue(edit, revision: revision, session: request.session))
            case .homebrewSearch(let query, let refresh):
                guard homebrewSearchSupported(), packagesSupported(), query.utf8.count <= 96 else {
                    return .failed("Update Guest or shorten the Homebrew search.")
                }
                let result = await homebrew.search(query, refresh: refresh)
                guard !stopping, current() == request.session else { return .failed("The Guest session ended.") }
                return .homebrewSearch(result, connected: networkConnected())
            case .queue:
                guard let queue, queueSupported() else { return .failed("The installation queue is unavailable.") }
                return .queue(try queue.read())
            case .edit(let edit, let revision):
                if case .pinUpdate = edit { return .failed("Manage update pins in Manager.") }
                switch edit {
                case .downloadCodex, .approveDownload: return .failed("Select a release from the Mac catalog.")
                default: break
                }
                return .queue(try editQueue(edit, revision: revision, session: request.session))
            case .checked(let job, let attempt, let check, let result):
                guard let queue, queueSupported() else { return .failed("The installation queue is unavailable.") }
                try queue.update {
                    try $0.checked(job: job, attempt: attempt, check: check, session: request.session, result: result)
                }
                let state = try queue.read()
                updateAttention(state)
                return .accepted
            case .onlineResult(let job, let attempt, let result):
                guard let queue, queueSupported(), onlineToolsSupported(), guestAttempt?.id == attempt else {
                    return .failed("Reconnect Guest and check this online installation.")
                }
                try storage.release(attempt)
                let state = try queue.update {
                    try $0.finishOnline(job: job, attempt: attempt, session: request.session, result: result)
                    return $0
                }
                guestAttempt = nil
                updateAttention(state)
                return .accepted
            case .packageResult(let job, let attempt, let check, let result):
                guard let queue, queueSupported(), packagesSupported(), guestAttempt?.id == attempt else {
                    return .failed("Reconnect Guest and check this package.")
                }
                let state = try queue.update {
                    if $0.running?.package?.identity.kind == .cask, !homebrewSearchSupported() {
                        throw AgentVMError("Update Guest to check this Homebrew cask.")
                    }
                    try $0.finishPackage(
                        job: job, attempt: attempt, check: check, session: request.session, result: result)
                    return $0
                }
                guestAttempt = nil
                updateAttention(state)
                return .accepted
            case .inventoryFailed:
                finishCheck(session: request.session)
                inventoryStatus("Could not refresh Installed Software. Check Guest and try again.")
                return .accepted
            case .inventory(let entries, let packages, let check):
                let directory = storage.session.deletingLastPathComponent()
                var inventory = GuestSoftwareInventory.updated(
                    entries: entries, packages: packages, previous: GuestSoftwareInventory.read(from: directory),
                    at: Date())
                if let check {
                    guard issuedCheck?.id == check.id, issuedCheck?.session == request.session,
                        check.session == request.session
                    else { return .failed("This inventory check expired.") }
                    inventory.check = check
                }
                guard inventory.isValid else { throw AgentVMError("The software inventory is incomplete.") }
                try storage.catalog.library.write(inventory, to: directory.appending(path: "software.json"))
                finishCheck(session: request.session, inventory: inventory)
                inventoryStatus(entries == nil ? "Could not refresh applications and tools. Check Guest." : nil)
                return .accepted
            case .poll:
                if let review, !review.approved, review.session == request.session, updatesSupported(),
                    issuedCheck?.id != review.id
                {
                    issuedCheck = (review.id, request.session)
                    if networkConnected() { return .checkSystemUpdates(review.id) }
                    return .checkInventory(review.id)
                }
                if refreshInventory {
                    refreshInventory = false
                    return .refreshInventory
                }
                return try await poll(request.session)
            case .catalog:
                let items = try await Task.detached(priority: .utility) { [storage] in
                    try storage.catalog.catalog()
                }.value
                guard !stopping, request.session == current() else { return .failed("The Guest session ended.") }
                guard items.count <= 100 else { return .failed("The installer library is too large to display.") }
                return .catalog(items)
            case .prepare(let id, let item):
                guard let active = self.active, active.session == request.session, active.progress.request == id,
                    active.progress.phase == .waiting, pending?.id == item, let deadline = self.deadline,
                    .now < deadline,
                    worker == nil, queueSupported(), let job = try queue?.read().running,
                    job.state == .running, job.attempt == id, job.session == request.session, job.media?.id == item,
                    !job.needsInstallerBuild || workerAvailable()
                else { return .failed("Use the active installation queue request for this VM.") }
                pending = nil
                var progress = Wire.Progress(request: id, item: item, phase: .preparing)
                self.active = (request.session, progress)
                self.deadline = .now + .seconds(90)
                publish(progress)
                if job.xcodeAgreement != nil, !xcodeSetupSupported() {
                    throw AgentVMError("Update Guest before installing Xcode.")
                }
                let task = Task.detached(priority: .utility) { [storage] in
                    try storage.stage(item, request: id, job: job)
                }
                worker = task
                defer { worker = nil }
                var media = try await task.value
                media.update = job.update
                guard !stopping, request.session == current(), self.active?.progress.phase == .preparing else {
                    try storage.release(id)
                    throw AgentVMError("The Guest session ended.")
                }
                if job.needsInstallerBuild {
                    let folder = storage.setup.appending(path: "installers/\(id.uuidString)")
                    let manifest = try GuestDeveloperToolsJob.read(from: folder, id: id)
                    guard manifest.job.nativeSession == request.session, media.matches(manifest.job),
                        job.media == media.item, job.resumeXcode == media.resumeXcode
                    else { throw AgentVMError("The selected installer changed. Review it again in Manager.") }
                    nativeManifest = (id, manifest.digest)
                    progress.approvalTool = media.item.kind.tool
                }
                progress.phase = .installing
                self.deadline = .now + .seconds(300)
                self.active = (request.session, progress)
                publish(progress)
                return .ready(media)
            case .release(let id):
                guard var active, active.session == request.session, active.progress.request == id,
                    active.progress.phase != .preparing
                else { return .failed("This installer request is no longer active.") }
                try storage.release(id)
                installerLease = nil
                nativeManifest = nil
                if active.progress.phase == .installing || active.progress.phase == .attention {
                    active.progress.phase = .verifying
                    self.active = active
                    publish(active.progress)
                }
                return .accepted
            case .checkNativeInstall(let id, let manifest):
                // A VM socket identifies the VM, not the calling process. Return status only.
                guard let active, active.session == request.session, active.progress.request == id,
                    active.progress.phase == .attention
                        || (active.progress.phase == .verifying && active.progress.approvalTool == .xcode),
                    let deadline, .now < deadline,
                    queueSupported(), workerAvailable(), let job = try queue?.read().running,
                    job.state == .running, job.attempt == id, job.boot == boot, job.session == request.session,
                    job.needsInstallerBuild, job.media?.id == active.progress.item,
                    job.media?.kind.tool == active.progress.approvalTool,
                    job.resumeXcode != nil || installerLease != nil,
                    nativeManifest?.id == id, nativeManifest?.digest == manifest
                else { return .failed("This installation is no longer current. Review it again in Manager.") }
                return .accepted
            case .attention(let id, let preparing):
                guard var active, active.session == request.session, active.progress.request == id else {
                    return .failed("The installer request ended.")
                }
                if active.progress.phase == .attention, active.progress.preparingXcode == true,
                    preparing == false
                {
                    active.progress.preparingXcode = nil
                    self.active = active
                    publish(active.progress)
                    return .accepted
                }
                guard active.progress.phase == .installing || active.progress.phase == .verifying,
                    preparing != true || active.progress.approvalTool == .xcode
                else { return .failed("The installer request ended.") }
                active.progress.phase = .attention
                active.progress.preparingXcode = preparing
                self.active = active
                deadline = .now + .seconds(6700)
                publish(active.progress)
                return .accepted
            case .continuing(let id):
                guard var active, active.session == request.session, active.progress.request == id,
                    let deadline, .now < deadline
                else { return .failed("The installer request ended.") }
                if active.progress.phase == .verifying, active.progress.approvalTool == .xcode {
                    return .accepted
                }
                guard active.progress.phase == .attention else { return .failed("The installer request ended.") }
                active.progress.phase = .verifying
                active.progress.preparingXcode = nil
                self.active = active
                publish(active.progress)
                return .accepted
            case .xcodeInstalled(let id, let build, let step):
                let job = try queue?.read().running
                guard var active, active.session == request.session, active.progress.request == id,
                    active.progress.phase == .verifying, job?.attempt == id,
                    job?.xcodeAgreement == active.progress.item, build.isValid,
                    job?.expectedXcode == nil || job?.expectedXcode == build
                else { return .failed("The installed Xcode changed. Check First Launch in Guest.") }
                active.progress.xcodeBuild = build
                active.progress.xcodeStep = step
                self.active = active
                return publish(active.progress) ? .accepted : .failed("Could not save the installed Xcode build.")
            case .finish(
                let id, let version, let manual, let verified, let needsFirstLaunch, let build,
                let installed, let problem
            ):
                guard var active, active.session == request.session, active.progress.request == id,
                    active.progress.phase == .verifying || active.progress.phase == .attention,
                    version.map(GuestDetails.isVersionText) ?? true, build.map(GuestDetails.isVersionText) ?? true
                else { return .failed("The installer result does not match this request.") }
                if let installed {
                    let job = try queue?.read().running
                    guard job?.attempt == id, job?.xcodeAgreement == active.progress.item, installed.isValid,
                        job?.expectedXcode == nil || job?.expectedXcode == installed,
                        !manual, !verified, !needsFirstLaunch,
                        problem == nil ? version == installed.version && build == installed.build : version == nil
                    else { return .failed("The Xcode setup result does not match this request.") }
                }
                active.progress.phase = manual ? .manual : (version != nil || verified ? .complete : .failed)
                if let installed { active.progress.xcodeBuild = installed }
                active.progress.setupProblem = problem
                active.progress.version = version
                active.progress.build = build
                active.progress.needsFirstLaunch = needsFirstLaunch
                deadline = nil
                self.active = active
                guard publish(active.progress) else {
                    return .failed("Could not save the result. Guest will check the installation again.")
                }
                if let queue { updateAttention(try queue.read()) }
                return .accepted
            }
        } catch {
            if case .codexReleases = request.operation { return .failed(error.localizedDescription) }
            if case .downloadCodex = request.operation { return .failed(error.localizedDescription) }
            if case .edit = request.operation { return .failed(error.localizedDescription) }
            if case .poll = request.operation, let error = error as? AgentVMError {
                return .failed(error.localizedDescription)
            }
            if case .prepare(let id, _) = request.operation, active?.progress.phase == .preparing {
                let reason = error as? Wire.Progress.MediaFailure ?? .copyFailed
                abandon(id, mediaFailure: reason)
                return .failed(reason.message)
            }
            if case .inventory = request.operation {
                finishCheck(session: request.session)
                inventoryStatus("Could not save Installed Software. Try Refresh again.")
                return .failed("Could not save the software inventory.")
            }
            return .failed("Could not prepare the installer. Refresh the library and try again.")
        }
    }
}
