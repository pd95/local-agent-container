import Foundation

struct GuestInstallationQueue: Codable, Equatable, Sendable {
    struct Target: Codable, Equatable, Sendable {
        let product: String
        let version: String?
        let tool: GuestDeveloperTool?
        let bundleID: String?

        init(_ item: GuestInstallerItem) {
            product = item.product
            version = item.version
            tool = item.kind.tool
            bundleID = item.bundleID
        }

        init(latest tool: GuestDeveloperTool) {
            product = tool.title
            version = nil
            self.tool = tool
            bundleID = nil
        }

        init(_ offer: GuestCodexOffer) {
            product = GuestDeveloperTool.codex.title
            version = offer.version
            tool = .codex
            bundleID = nil
        }

        init(_ package: GuestPackageRequest) {
            product = package.title
            version = nil
            tool = nil
            bundleID = nil
        }

        init(guided update: GuestSoftwareUpdate) {
            switch update.source {
            case .tool(let tool, _): product = tool.title
            case .formula(let request, _): product = request.title
            default: product = "macOS"
            }
            version = nil
            tool = nil
            bundleID = nil
        }

        var title: String { [product, version].compactMap { $0 }.joined(separator: " ") }
    }

    struct Job: Codable, Equatable, Identifiable, Sendable {
        enum State: String, Codable, Sendable {
            case waiting, downloading, running, interrupted, checking, verified, failed, manual, canceled
            case awaitingApproval
        }

        let id: UUID
        var target: Target
        var media: GuestInstallerItem?
        var latestCompatible: Bool?
        var offer: GuestCodexOffer?
        var downloadPinned: Bool?
        var downloadProblem: String?
        var needsDownloadApproval: Bool?
        let prerequisite: UUID?
        var state: State = .waiting
        var attempt: UUID?
        var check: UUID?
        var checkInconclusive: Bool?
        var boot: UUID?
        var session: GuestShutdown.Session?
        var observedVersion: String?
        var observedBuild: String?
        var needsFirstLaunch: Bool?
        var superseded: Bool?
        var launchForSetup: Bool?
        var progress: GuestInstallerWire.Progress?

        var xcodeAgreement: String?
        var resumeXcode: GuestXcodeBuild?
        var expectedXcode: GuestXcodeBuild? { resumeXcode ?? progress?.xcodeBuild }
        var package: GuestPackageRequest?
        var packageProblem: GuestPackageTools.Problem?
        var packageRetry: Bool?
        var cancelRequested: Bool?
        var dismissed: Bool?
        var onlineTool: GuestDeveloperTool?
        var onlineProblem: String?
        var manualConfirmed: Bool?
        var update: GuestSoftwareUpdate?
        var updateStarted: Bool?
        var updateUser: UInt32?
        var updateResult: GuestSoftwareInventory.Check?
        var lastUpdateCheck: UUID?

        var firstLaunchCheck: Bool { target.tool == .xcode && media == nil }
        var xcodeSetupSummary: String {
            if let installed = expectedXcode { return "\(installed.version) (\(installed.build))" }
            return state == .checking ? "Checking…" : "Installing…"
        }

        var canRecheckUpdate: Bool {
            updateStarted == true && update != nil && package != nil
        }
        var needsInstallerBuild: Bool {
            onlineTool != nil || (media?.kind.tool != nil && media?.kind != .codex)
        }

        var title: String {
            if let reason = progress?.mediaFailure, let media, state == .failed || state == .interrupted {
                return "\(media.name) · \(reason.message)"
            }
            if let update, let problem = downloadProblem, state == .failed {
                return "\(update.installed) → \(update.offered ?? "?") · \(problem)"
            }
            return switch state {
            case .awaitingApproval:
                downloadProblem ?? update?.instructions ?? "Check the update in Guest."
            case .waiting:
                if packageProblem == .network {
                    "Waiting for Guest networking"
                } else if update?.needsNetwork == true {
                    "Queued · Requires Guest networking"
                } else if onlineTool != nil {
                    "Queued · Requires Guest networking"
                } else if let offer, media == nil {
                    downloadPinned == true ? "Queued for download · \(offer.label)" : "Latest Compatible · Download"
                } else {
                    latestCompatible == true && media == nil ? "Latest Compatible · On startup" : "Queued"
                }
            case .downloading: "Downloading on the Mac…"
            case .running:
                if cancelRequested == true {
                    "Canceling in Guest…"
                } else if onlineTool != nil {
                    "Installing online in Guest…"
                } else if package != nil {
                    "Checking and installing in Guest…"
                } else {
                    progress?.title ?? "Starting…"
                }
            case .checking:
                firstLaunchCheck || xcodeAgreement != nil ? "Checking first launch…" : "Checking installation…"
            case .interrupted:
                if let onlineProblem {
                    onlineProblem
                } else if xcodeAgreement != nil {
                    if let installed = expectedXcode {
                        "Check first launch for Xcode \(installed.version) (\(installed.build))."
                    } else {
                        progress?.setupProblem ?? "No verified Xcode build. Check Guest before choosing a replacement."
                    }
                } else if checkInconclusive == true {
                    "Couldn’t verify. Check in Guest before retrying."
                } else {
                    "Interrupted. Check installation before retrying."
                }
            case .verified:
                if superseded == true {
                    "Xcode changed. Check or dismiss this result."
                } else if needsFirstLaunch == true {
                    "Open Xcode to finish setup."
                } else if firstLaunchCheck || xcodeAgreement != nil {
                    "Ready · \(observedVersion ?? "") (\(observedBuild ?? ""))"
                } else {
                    observedVersion.map { "Verified \($0)" } ?? "Verified"
                }
            case .failed:
                if expectedXcode != nil, xcodeAgreement != nil {
                    progress?.setupProblem ?? "Xcode installed · Setup incomplete"
                } else {
                    onlineProblem ?? packageProblem?.message ?? downloadProblem
                        ?? (firstLaunchCheck ? "Couldn’t verify Xcode" : "Installation not verified")
                }
            case .manual:
                manualConfirmed == true ? "Marked done · Unverified" : "Finish in Guest. Installation unverified."
            case .canceled: packageProblem?.message ?? "Canceled"
            }
        }
    }

    enum Edit: Codable, Sendable {
        case add(GuestInstallerItem, after: UUID? = nil)
        case installXcode(GuestInstallerItem, after: UUID? = nil)
        case finishXcode(UUID)
        case addPackage(GuestPackageRequest, after: UUID? = nil)
        case installOnline(GuestDeveloperTool, after: UUID? = nil)
        case latestCodex(after: UUID? = nil)
        case downloadCodex(GuestCodexOffer, latest: Bool, after: UUID? = nil)
        case approveDownload(UUID, GuestCodexOffer)
        case checkXcode
        case openXcodeForSetup
        case pause(Bool)
        case move(UUID, earlier: Bool)
        case cancel(UUID)
        case check(UUID)
        case retry(UUID)
        case retryUnverified(UUID)
        case replaceInstaller(UUID, GuestInstallerItem)
        case discard(UUID)
        case confirmManual(UUID)
        case clearCompleted
        case pinUpdate(String, Bool)

        static func install(_ item: GuestInstallerItem, after: UUID? = nil) -> Self {
            item.kind == .xcode ? .installXcode(item, after: after) : .add(item, after: after)
        }

        var addsPackage: Bool {
            if case .addPackage = self { return true }
            return false
        }

        var addsOnlineTool: Bool {
            if case .installOnline = self { return true }
            return false
        }
    }

    enum Observation: Codable, Sendable {
        case installed(String)
        case absent
        case unknown
        case xcode(version: String, build: String, ready: Bool)
        case signedXcode(GuestXcodeBuild, ready: Bool)
    }

    let vm: UUID
    private(set) var revision: UUID
    private(set) var jobs: [Job] = []
    private(set) var paused = false
    private(set) var shutdown: Shutdown?
    private(set) var setupJobs: Set<UUID>?
    private(set) var pinnedUpdates: Set<String>?

    mutating func enqueueUpdates(
        _ updates: [GuestSoftwareUpdate], inventory: GuestSoftwareInventory, revision expected: UUID
    ) throws {
        guard revision == expected, !updates.isEmpty, updates.count <= 40 - jobs.count,
            !hasUnfinishedWork, setupJobs == nil, shutdown == nil, inventory.isValid, inventory.complete,
            Set(updates.map(\.id)).count == updates.count,
            updates.allSatisfy({ $0.allowed(pins: pinnedUpdates) && $0.matches(inventory) })
        else { throw GuestDeveloperToolsError("Check for updates again after finishing the current queue.") }
        var copy = self
        var after: UUID?
        for update in updates {
            let edit: Edit
            switch update.source {
            case .library(let item): edit = .add(item, after: after)
            case .download(let offer): edit = .downloadCodex(offer, latest: false, after: after)
            case .python(let request, _), .formula(let request, _): edit = .addPackage(request, after: after)
            case .macOS, .tool:
                let job = Job(
                    id: UUID(), target: .init(guided: update), prerequisite: after, update: update,
                    updateStarted: false, updateUser: inventory.check?.session.user)
                copy.jobs.append(job)
                copy.revision = UUID()
                after = job.id
                continue
            }
            try copy.edit(edit, revision: copy.revision)
            copy.jobs[copy.jobs.count - 1].update = update
            copy.jobs[copy.jobs.count - 1].updateStarted = false
            copy.jobs[copy.jobs.count - 1].updateUser = inventory.check?.session.user
            after = copy.jobs.last?.id
        }
        self = copy
    }

    mutating func beginGuidedUpdate(_ job: Job, session: GuestShutdown.Session) throws {
        guard next?.id == job.id, job.update?.instructions != nil, job.updateUser == session.user,
            let index = jobs.firstIndex(where: { $0.id == job.id })
        else { throw unavailable }
        jobs[index].state = .awaitingApproval
        jobs[index].updateStarted = true
        jobs[index].session = session
        jobs[index].lastUpdateCheck = session.guestBoot
        revision = UUID()
    }

    mutating func verifyGuidedUpdate(session: GuestShutdown.Session, inventory: GuestSoftwareInventory?) throws {
        guard let job = awaitingApproval, let original = job.session, let update = job.update,
            let index = jobs.firstIndex(where: { $0.id == job.id })
        else { throw unavailable }
        jobs[index].lastUpdateCheck = session.guestBoot
        if let inventory, let check = inventory.check, check.session == session,
            update.verified(in: inventory, after: original)
        {
            jobs[index].state = .verified
            jobs[index].updateResult = check
            jobs[index].observedVersion = update.offered
            if case .macOS = update.source {
                jobs[index].observedVersion = check.system.release
                jobs[index].observedBuild = check.system.build
            }
            jobs[index].downloadProblem = nil
        } else {
            let reason: String
            if session.user != original.user {
                reason = "Sign in to the original Guest account."
            } else if let inventory, inventory.complete, case .macOS = update.source {
                let current = inventory.check?.system.summary ?? "Unknown"
                reason = "Observed macOS \(current). Verify the target and restart."
            } else {
                reason = "The requested version is unverified."
            }
            jobs[index].downloadProblem = "\(reason) Check again after updating in Guest."
        }
        revision = UUID()
    }

    struct Shutdown: Codable, Equatable, Sendable {
        let boot: UUID
        let job: UUID
    }

    init(vm: UUID) {
        self.vm = vm
        revision = vm
    }

    func initialQueue(for vmID: UUID) throws -> Self {
        var queue = Self(vm: vmID)
        var ids: [UUID: UUID] = [:]
        for job in jobs where job.state != .canceled {
            guard job.state == .waiting, ids[job.id] == nil else { throw unavailable }
            let after = job.prerequisite.flatMap { ids[$0] }
            guard job.prerequisite == nil || after != nil else { throw unavailable }
            let edit: Edit
            if let tool = job.onlineTool {
                edit = .installOnline(tool, after: after)
            } else if let offer = job.offer {
                edit = .downloadCodex(offer, latest: job.downloadPinned != true, after: after)
            } else if let item = job.media {
                guard item.kind != .xcode || job.xcodeAgreement == item.id else { throw unavailable }
                edit = .install(item, after: after)
            } else if job.latestCompatible == true {
                edit = .latestCodex(after: after)
            } else {
                throw unavailable
            }
            try queue.edit(edit, revision: queue.revision)
            ids[job.id] = queue.jobs.last?.id
        }
        queue.setupJobs = Set(queue.jobs.map(\.id))
        return queue
    }

    func completed(_ required: Set<UUID>) -> Bool {
        let verified = jobs.filter {
            ($0.state == .verified && $0.needsFirstLaunch != true && $0.superseded != true)
                || ($0.state == .manual && $0.manualConfirmed == true)
        }
        return required.isSubset(of: Set(verified.map(\.id)))
    }

    mutating func releaseSetupJobs(_ required: Set<UUID>) {
        guard setupJobs == required, completed(required) else { return }
        setupJobs = nil
        revision = UUID()
    }

    var running: Job? { jobs.first { $0.state == .running || $0.state == .checking || $0.state == .downloading } }
    var awaitingApproval: Job? { jobs.first { $0.state == .awaitingApproval } }
    var waiting: [Job] { jobs.filter { $0.state == .waiting } }
    var visibleJobs: [Job] { jobs.filter { $0.dismissed != true } }
    var canStartNow: Bool { !paused && running == nil && waiting.isEmpty }
    var hasUnfinishedWork: Bool {
        jobs.contains {
            ($0.state != .verified && $0.state != .canceled && $0.manualConfirmed != true)
                || $0.needsFirstLaunch == true || $0.superseded == true
        }
    }

    var hasUnverifiedUpdates: Bool {
        var checked = Set<String>()
        for job in jobs.reversed() {
            if job.state == .canceled && job.updateStarted == false { continue }
            if let update = job.update, checked.insert(update.id).inserted, job.state != .verified {
                return true
            }
        }
        return false
    }
    var next: Job? { next(connected: true) }
    private func eligible(connected: Bool) -> [Job] {
        guard canDispatch else { return [] }
        return waiting.filter {
            let needsNetwork = $0.onlineTool != nil || $0.packageProblem == .network || $0.update?.needsNetwork == true
            return blocker(for: $0) == nil && (connected || !needsNetwork)
        }
    }

    func installerJob(connected: Bool) -> UUID? {
        eligible(connected: connected).first(where: \.needsInstallerBuild)?.id
    }

    func next(connected: Bool, workerAvailable: Bool = true) -> Job? {
        eligible(connected: connected).first { workerAvailable || !$0.needsInstallerBuild }
    }
    var firstLaunchJob: Job? {
        jobs.first { $0.needsFirstLaunch == true && $0.superseded != true && $0.state != .running }
    }
    private var canDispatch: Bool { !paused && running == nil && awaitingApproval == nil }

    func blocker(for job: Job) -> Job? {
        guard let id = job.prerequisite else { return nil }
        return jobs.first {
            let done = $0.state == .verified || $0.manualConfirmed == true
            return $0.id == id && (!done || $0.needsFirstLaunch == true || $0.superseded == true)
        }
    }

    func replacements(for item: GuestInstallerItem) -> [Job] {
        jobs.filter {
            $0.dismissed != true && $0.media?.kind == item.kind && $0.offer == nil && $0.update == nil
                && ($0.state == .failed && $0.expectedXcode == nil
                    || $0.state == .interrupted && $0.checkInconclusive == true)
        }
    }

    func canReplace(_ job: Job, with item: GuestInstallerItem) -> Bool {
        replacements(for: item).contains(job)
    }

    mutating func edit(_ edit: Edit, revision expected: UUID) throws {
        guard expected == revision else { throw GuestDeveloperToolsError("The queue changed. Refresh and try again.") }
        switch edit {
        case .pinUpdate(let id, let pinned):
            guard !id.isEmpty, id.utf8.count <= 255, !hasUnfinishedWork else { throw unavailable }
            var pins = pinnedUpdates ?? []
            if pinned {
                pins.insert(id)
            } else {
                pins.remove(id)
            }
            guard pins.count <= 256 else { throw unavailable }
            pinnedUpdates = pins
        case .installOnline(let tool, let after):
            guard tool.supportsOnlineInstallation, jobs.count < 40,
                after == nil || jobs.contains(where: { $0.id == after }),
                !jobs.contains(where: {
                    $0.target.tool == tool && $0.state != .verified && $0.state != .canceled
                })
            else { throw GuestDeveloperToolsError("Check the online tool, existing requests and prerequisite.") }
            jobs.append(.init(id: UUID(), target: .init(latest: tool), prerequisite: after, onlineTool: tool))
        case .addPackage(let request, let after):
            guard request.isValid, jobs.count < 40, after == nil || jobs.contains(where: { $0.id == after })
            else { throw GuestDeveloperToolsError("Check the package, destination, queue size and prerequisite.") }
            let duplicate = jobs.contains {
                $0.package?.identity == request.identity && $0.state != .verified && $0.state != .canceled
            }
            guard !duplicate else {
                throw GuestDeveloperToolsError("This package already has a request for this destination.")
            }
            jobs.append(.init(id: UUID(), target: .init(request), media: nil, prerequisite: after, package: request))
        case .add(let item, let after), .installXcode(let item, let after):
            let pending: [Job.State] = [.waiting, .running, .checking, .interrupted]
            guard item.isValid, jobs.count < 40, after == nil || jobs.contains(where: { $0.id == after }),
                !jobs.contains(where: { $0.media == item && pending.contains($0.state) })
            else { throw GuestDeveloperToolsError("Check the selection, queue size and prerequisite.") }
            var job = Job(id: UUID(), target: .init(item), media: item, prerequisite: after)
            if case .installXcode = edit {
                guard item.kind == .xcode else { throw unavailable }
                job.xcodeAgreement = item.id
            }
            jobs.append(job)
        case .finishXcode(let id):
            guard let index = jobs.firstIndex(where: { $0.id == id && $0.state == .failed && $0.superseded != true }),
                let installed = jobs[index].expectedXcode, installed.isValid,
                jobs[index].xcodeAgreement == jobs[index].media?.id, jobs[index].media?.kind == .xcode
            else { throw unavailable }
            reset(index)
            jobs[index].resumeXcode = installed
            jobs[index].needsFirstLaunch = true
            jobs[index].observedVersion = installed.version
            jobs[index].observedBuild = installed.build
        case .latestCodex(let after):
            guard jobs.count < 40, after == nil || jobs.contains(where: { $0.id == after }),
                !waiting.contains(where: { $0.latestCompatible == true && $0.media == nil })
            else { throw unavailable }
            jobs.append(
                .init(
                    id: UUID(), target: .init(latest: .codex), media: nil, latestCompatible: true, prerequisite: after))
        case .downloadCodex(let offer, let latest, let after):
            guard offer.isValid, jobs.count < 40, after == nil || jobs.contains(where: { $0.id == after }),
                !jobs.contains(where: { $0.offer == offer && $0.state != .verified && $0.state != .canceled })
            else { throw unavailable }
            jobs.append(
                .init(
                    id: UUID(), target: .init(offer), media: nil, latestCompatible: latest, offer: offer,
                    downloadPinned: !latest, prerequisite: after))
        case .approveDownload(let id, let offer):
            let match = jobs.firstIndex { $0.id == id && $0.needsDownloadApproval == true }
            guard offer.isValid, let index = match, jobs[index].update == nil, let previous = jobs[index].offer,
                offer.version.compare(previous.version, options: .numeric) != .orderedAscending
            else { throw unavailable }
            reset(index)
            jobs[index].offer = offer
            jobs[index].target = .init(offer)
            jobs[index].downloadPinned = true
            jobs[index].needsDownloadApproval = nil
        case .checkXcode, .openXcodeForSetup:
            if let original = firstLaunchJob, original.xcodeAgreement != nil,
                original.state == .failed || original.state == .interrupted
            {
                // Recheck the original attempt, preserving its agreement, signed build and dependents.
                try self.edit(.check(original.id), revision: expected)
                if case .openXcodeForSetup = edit, let index = jobs.firstIndex(where: { $0.id == original.id }) {
                    jobs[index].launchForSetup = true
                }
                return
            }
            let pending = jobs.contains { $0.firstLaunchCheck && ($0.state == .waiting || $0.state == .checking) }
            guard jobs.count < 40, !pending else { throw unavailable }
            var job = Job(id: UUID(), target: .init(latest: .xcode), media: nil, prerequisite: nil)
            let latest = jobs.last { $0.target.tool == .xcode && $0.state == .verified && $0.superseded != true }
            job.resumeXcode = (firstLaunchJob ?? latest)?.expectedXcode
            if case .openXcodeForSetup = edit { job.launchForSetup = true }
            jobs.append(job)
        case .pause(let value):
            paused = value
        case .move(let id, let earlier):
            let order = jobs.indices.filter { jobs[$0].state == .waiting }
            guard let position = order.firstIndex(where: { jobs[$0].id == id }) else { throw unavailable }
            let next = position + (earlier ? -1 : 1)
            guard order.indices.contains(next) else { throw unavailable }
            jobs.swapAt(order[position], order[next])
        case .cancel(let id):
            guard setupJobs?.contains(id) != true else {
                throw GuestDeveloperToolsError("Pause the queue or retry this required setup installation.")
            }
            if let index = jobs.firstIndex(where: { $0.id == id && $0.state == .running && $0.package != nil }) {
                jobs[index].cancelRequested = true
                break
            }
            let match = jobs.firstIndex {
                let unresolved = $0.update != nil && ($0.state == .failed || $0.state == .interrupted)
                let pending = $0.state == .waiting || $0.state == .downloading || $0.state == .awaitingApproval
                return $0.id == id && (unresolved || pending)
            }
            guard let index = match else { throw unavailable }
            jobs[index].state = .canceled
        case .check(let id):
            if let index = jobs.firstIndex(where: { $0.id == id && $0.canRecheckUpdate }),
                jobs[index].state == .canceled || jobs[index].state == .failed
            {
                let latest = jobs.last {
                    $0.update?.id == jobs[index].update?.id && ($0.state != .canceled || $0.updateStarted != false)
                }
                guard running == nil, awaitingApproval == nil, latest?.id == id else { throw unavailable }
                jobs[index].state = .checking
                if jobs[index].attempt == nil { jobs[index].attempt = UUID() }
                jobs[index].packageProblem = nil
                jobs[index].session = nil
                jobs[index].checkInconclusive = nil
                break
            }
            let guided = jobs.lastIndex { $0.id == id && $0.update?.instructions != nil && $0.session != nil }
            if let index = guided {
                let latest = jobs.last {
                    $0.update?.id == jobs[index].update?.id && ($0.state != .canceled || $0.updateStarted != false)
                }
                let canceled = jobs[index].state == .canceled && latest?.id == id && awaitingApproval == nil
                guard running == nil, jobs[index].state == .awaitingApproval || canceled else { throw unavailable }
                jobs[index].state = .awaitingApproval
                jobs[index].lastUpdateCheck = nil
                jobs[index].downloadProblem = nil
                break
            }
            let match = jobs.firstIndex {
                $0.id == id && $0.superseded != true && $0.dismissed != true
                    && ($0.state == .interrupted || ($0.state == .failed && $0.expectedXcode != nil))
            }
            guard running == nil, let index = match else { throw unavailable }
            jobs[index].state = .checking
            jobs[index].session = nil
            jobs[index].checkInconclusive = nil
        case .retry(let id):
            guard let index = jobs.firstIndex(where: { $0.id == id && ($0.state == .failed || $0.state == .canceled) }),
                jobs[index].needsDownloadApproval != true, jobs[index].expectedXcode == nil
            else {
                throw unavailable
            }
            if jobs[index].state == .canceled {
                guard let update = jobs[index].update, update.allowed(pins: pinnedUpdates),
                    jobs.last(where: { $0.update?.id == update.id })?.id == id, running == nil,
                    awaitingApproval == nil
                else { throw unavailable }
                jobs[index].dismissed = nil
            }
            reset(index)
        case .retryUnverified(let id):
            let match = jobs.firstIndex {
                $0.id == id && $0.state == .interrupted && $0.checkInconclusive == true && $0.xcodeAgreement == nil
            }
            guard let index = match else { throw unavailable }
            reset(index)
        case .replaceInstaller(let id, let item):
            guard jobs.first(where: { $0.id == id })?.update == nil else { throw unavailable }
            guard item.isValid, replacements(for: item).contains(where: { $0.id == id }),
                let index = jobs.firstIndex(where: { $0.id == id })
            else { throw unavailable }
            reset(index)
            jobs[index].target = .init(item)
            jobs[index].media = item
            jobs[index].latestCompatible = nil
            jobs[index].resumeXcode = nil
            jobs[index].superseded = nil
            jobs[index].xcodeAgreement = item.kind == .xcode ? item.id : nil
        case .confirmManual(let id):
            guard let index = jobs.firstIndex(where: { $0.id == id && $0.state == .manual && $0.update == nil })
            else { throw unavailable }
            jobs[index].manualConfirmed = true
        case .discard(let id):
            guard setupJobs?.contains(id) != true else {
                throw GuestDeveloperToolsError("Retry this required setup installation before completing setup.")
            }
            let removable: [Job.State] = [.failed, .manual, .interrupted]
            let match = jobs.firstIndex {
                $0.id == id
                    && (removable.contains($0.state)
                        || $0.state == .verified && ($0.needsFirstLaunch == true || $0.superseded == true))
            }
            guard let index = match else {
                throw unavailable
            }
            jobs[index].state = .canceled
            jobs[index].dismissed = true
            jobs[index].needsDownloadApproval = nil
            jobs[index].needsFirstLaunch = nil
            jobs[index].superseded = nil
        case .clearCompleted:
            let required = Set(jobs.compactMap(\.prerequisite)).union(setupJobs ?? [])
            let pendingUpdates = hasUnverifiedUpdates
            jobs.removeAll {
                ($0.state == .verified || $0.state == .canceled) && $0.needsFirstLaunch != true
                    && $0.superseded != true
                    && !required.contains($0.id) && ($0.update == nil || !pendingUpdates)
            }
        }
        shutdown = nil
        revision = UUID()
    }

    mutating func schedule(_ edit: Edit, revision: UUID, shutdownBoot: UUID?) throws {
        guard canStartNow, !hasUnfinishedWork else {
            throw GuestDeveloperToolsError("Finish the existing queue before starting a dedicated installation boot.")
        }
        let count = jobs.count
        try self.edit(edit, revision: revision)
        guard jobs.count == count + 1, let job = jobs.last, blocker(for: job) == nil else { throw unavailable }
        if let shutdownBoot { shutdown = .init(boot: shutdownBoot, job: job.id) }
    }

    mutating func disarmShutdown(boot: UUID) {
        guard shutdown?.boot == boot else { return }
        shutdown = nil
        revision = UUID()
    }

    mutating func takeShutdown(boot: UUID, session: GuestShutdown.Session) -> Bool {
        guard let shutdown, shutdown.boot == boot, let job = jobs.first(where: { $0.id == shutdown.job }),
            job.state == .verified, job.boot == boot, job.session == session,
            job.progress?.phase == .complete || (job.onlineTool != nil && job.observedVersion != nil),
            job.progress?.needsFirstLaunch != true, !hasUnfinishedWork, canStartNow
        else { return false }
        disarmShutdown(boot: boot)
        return true
    }

    mutating func resolveLatest(
        _ item: GuestInstallerItem?, revision expected: UUID, connected: Bool = true, workerAvailable: Bool = true
    ) throws {
        guard expected == revision, let job = next(connected: connected, workerAvailable: workerAvailable),
            job.latestCompatible == true,
            job.media == nil,
            let index = jobs.firstIndex(where: { $0.id == job.id })
        else { throw unavailable }
        if let item, item.kind == .codex, item.isValid, let version = item.version,
            GuestInstallerItem.isVersion(version)
        {
            jobs[index].media = item
            jobs[index].target = .init(item)
        } else {
            jobs[index].state = .failed
            shutdown = nil
        }
        revision = UUID()
    }

    private var unavailable: GuestDeveloperToolsError {
        GuestDeveloperToolsError("This job is no longer available for that action.")
    }

    private mutating func reset(_ index: Int) {
        if jobs[index].package != nil {
            let beforeCreation = jobs[index].packageProblem == .network || jobs[index].packageProblem == .pythonMissing
            jobs[index].packageRetry = jobs[index].packageRetry == true || !beforeCreation
            jobs[index].packageProblem = nil
            jobs[index].cancelRequested = nil
        }
        jobs[index].state = .waiting
        jobs[index].attempt = nil
        jobs[index].check = nil
        jobs[index].checkInconclusive = nil
        jobs[index].boot = nil
        jobs[index].session = nil
        jobs[index].progress = nil
        jobs[index].downloadProblem = nil
        jobs[index].onlineProblem = nil
        jobs[index].observedVersion = nil
        jobs[index].observedBuild = nil
        jobs[index].needsFirstLaunch = nil
    }

    mutating func beginDownload(
        _ offer: GuestCodexOffer, revision expected: UUID, boot: UUID, session: GuestShutdown.Session,
        connected: Bool = true, workerAvailable: Bool = true
    ) throws -> Job {
        guard revision == expected, let job = next(connected: connected, workerAvailable: workerAvailable),
            let approved = job.offer, job.media == nil,
            let index = jobs.firstIndex(where: { $0.id == job.id }), offer.isValid
        else { throw unavailable }
        if job.downloadPinned == true {
            guard offer == approved else { throw unavailable }
        } else {
            guard offer.bytes <= approved.bytes else {
                throw GuestDeveloperToolsError("The latest package is larger. Confirm the new size before downloading.")
            }
            guard offer.version.compare(approved.version, options: .numeric) != .orderedAscending else {
                throw GuestDeveloperToolsError("The selected Codex release is unavailable. Choose another version.")
            }
        }
        jobs[index].offer = offer
        jobs[index].target = .init(offer)
        jobs[index].downloadPinned = true
        jobs[index].attempt = UUID()
        jobs[index].boot = boot
        jobs[index].session = session
        jobs[index].state = .downloading
        revision = UUID()
        return jobs[index]
    }

    mutating func finishDownload(_ job: Job, item: GuestInstallerItem?, error: String?) {
        let match = jobs.firstIndex {
            $0.id == job.id && $0.attempt == job.attempt && $0.state == .downloading
        }
        guard let index = match else { return }
        if let item, item.kind == .codex, item.version == job.offer?.version, item.bytes == job.offer?.bytes {
            jobs[index].media = item
            jobs[index].state = .waiting
        } else {
            jobs[index].state = .failed
            jobs[index].downloadProblem = error ?? "Download failed. Retry or choose another version."
            shutdown = nil
        }
        revision = UUID()
    }

    mutating func failSelection(_ job: Job, message: String, needsApproval: Bool = false) {
        guard let index = jobs.firstIndex(where: { $0.id == job.id && $0.state == .waiting }) else { return }
        jobs[index].downloadProblem = message
        jobs[index].needsDownloadApproval = needsApproval
        jobs[index].state = .failed
        shutdown = nil
        revision = UUID()
    }

    mutating func claim(
        boot: UUID, session: GuestShutdown.Session, recovering: Bool = false, connected: Bool = true,
        workerAvailable: Bool = true
    ) -> Job? {
        if let shutdown, shutdown.boot != boot { disarmShutdown(boot: shutdown.boot) }
        guard awaitingApproval == nil else { return nil }
        if let active = running {
            if let user = active.updateUser, user != session.user {
                guard let index = jobs.firstIndex(where: { $0.id == active.id }) else { return nil }
                jobs[index].state = .interrupted
                jobs[index].onlineProblem = "Sign in to the original Guest account to check this update."
                revision = UUID()
                return nil
            }
            if active.state == .downloading {
                if recovering || active.boot != boot || active.session != session {
                    finishDownload(active, item: nil, error: "Download interrupted. Retry the selected version.")
                }
                return nil
            }
            if active.boot == boot, active.session == session, !recovering {
                return active.state == .checking ? active : nil
            }
            guard let index = jobs.firstIndex(where: { $0.id == active.id }) else { return nil }
            jobs[index].state = .checking
            shutdown = nil
            jobs[index].check = UUID()
            jobs[index].boot = boot
            jobs[index].session = session
            revision = UUID()
            let dispatch = jobs[index]
            jobs[index].launchForSetup = nil
            return dispatch
        }
        guard let next = next(connected: connected, workerAvailable: workerAvailable),
            next.media != nil || next.firstLaunchCheck || next.package != nil || next.onlineTool != nil,
            let index = jobs.firstIndex(where: { $0.id == next.id })
        else { return nil }
        if next.offer != nil, let owner = next.session, owner != session || next.boot != boot {
            failSelection(next, message: "Guest changed after the download. Retry the selected version.")
            return nil
        }
        if let user = next.updateUser, user != session.user {
            failSelection(next, message: "Sign in to the original Guest account to continue this update.")
            return nil
        }
        jobs[index].state = next.firstLaunchCheck ? .checking : .running
        if next.update != nil {
            jobs[index].updateStarted = true
            jobs[index].updateUser = session.user
        }
        jobs[index].packageProblem = nil
        if next.firstLaunchCheck { jobs[index].check = UUID() }
        jobs[index].boot = boot
        jobs[index].session = session
        jobs[index].attempt = UUID()
        revision = UUID()
        let dispatch = jobs[index]
        // A lost reply may repeat a read-only check, but must never reopen Xcode.
        jobs[index].launchForSetup = nil
        return dispatch
    }

    mutating func record(_ progress: GuestInstallerWire.Progress, session: GuestShutdown.Session) {
        let match = jobs.firstIndex {
            $0.package == nil && $0.onlineTool == nil && $0.state == .running && $0.attempt == progress.request
                && $0.session == session
        }
        guard let index = match else { return }
        var progress = progress
        if jobs[index].xcodeAgreement != nil {
            guard progress.item == jobs[index].xcodeAgreement else { return }
            if let pinned = jobs[index].expectedXcode {
                guard progress.xcodeBuild == nil || progress.xcodeBuild == pinned else { return }
                progress.xcodeBuild = pinned
            }
            if let build = progress.xcodeBuild {
                guard build.isValid else { return }
                jobs[index].observedVersion = build.version
                jobs[index].observedBuild = build.build
                if !progress.busy { jobs[index].needsFirstLaunch = true }
            }
        }
        jobs[index].progress = progress
        switch progress.phase {
        case .complete:
            if let update = jobs[index].update, progress.version != update.offered {
                jobs[index].state = .interrupted
                shutdown = nil
                break
            }
            if jobs[index].xcodeAgreement != nil,
                progress.needsFirstLaunch != false || progress.xcodeBuild?.isValid != true
                    || progress.version != progress.xcodeBuild?.version || progress.build != progress.xcodeBuild?.build
                    || (jobs[index].resumeXcode != nil && progress.xcodeBuild != jobs[index].resumeXcode)
            {
                jobs[index].state = .interrupted
                shutdown = nil
                break
            }
            jobs[index].observedVersion = progress.version
            jobs[index].observedBuild = progress.build
            jobs[index].needsFirstLaunch = progress.needsFirstLaunch
            jobs[index].state = .verified
            if progress.needsFirstLaunch == true { shutdown = nil }
        case .manual:
            jobs[index].state = .manual
            shutdown = nil
        case .failed:
            if let installed = jobs[index].expectedXcode, jobs[index].xcodeAgreement != nil {
                jobs[index].state = .failed
                jobs[index].observedVersion = installed.version
                jobs[index].observedBuild = installed.build
                jobs[index].needsFirstLaunch = true
            } else {
                jobs[index].state = .interrupted
            }
            shutdown = nil
        default: break
        }
        revision = UUID()
    }

    mutating func finishOnline(
        job: UUID, attempt: UUID, session: GuestShutdown.Session, result: GuestDeveloperToolsReport.Result
    ) throws {
        let match = jobs.firstIndex {
            $0.id == job && $0.attempt == attempt && $0.session == session && $0.state == .running
                && $0.onlineTool == result.tool
        }
        guard result.isValid, let index = match else { throw unavailable }
        if let version = result.version, result.failure == nil {
            jobs[index].observedVersion = version
            jobs[index].state = .verified
        } else {
            jobs[index].state = .interrupted
            jobs[index].onlineProblem = result.failure
            shutdown = nil
        }
        revision = UUID()
    }

    mutating func finishPackage(
        job: UUID, attempt: UUID, check: UUID?, session: GuestShutdown.Session, result: GuestPackageTools.Result
    ) throws {
        let match = jobs.firstIndex {
            $0.id == job && $0.attempt == attempt && $0.session == session && $0.check == check
                && $0.state == (check == nil ? .running : .checking)
        }
        guard let index = match, let package = jobs[index].package else { throw unavailable }
        let expected = jobs[index].update?.offered
        switch result {
        case .installed(let version) where package.accepts(version) && (expected == nil || version == expected):
            jobs[index].state = .verified
            jobs[index].observedVersion = version
        case .problem(.canceled) where jobs[index].cancelRequested == true,
            .problem(.network) where jobs[index].cancelRequested == true,
            .absent where jobs[index].cancelRequested == true:
            jobs[index].state = .canceled
            jobs[index].packageProblem = .canceled
        case .problem(.network) where package.identity.ecosystem == .homebrew && check == nil:
            jobs[index].state = .waiting
            jobs[index].packageProblem = .network
            jobs[index].attempt = nil
            jobs[index].session = nil
            jobs[index].boot = nil
        case .problem(let problem) where problem != .unverified && problem != .canceled:
            jobs[index].state = .failed
            jobs[index].packageProblem = problem
        case .absent:
            jobs[index].state = .failed
            jobs[index].packageProblem = .failed
        default:
            jobs[index].state = .interrupted
            jobs[index].checkInconclusive = check != nil
        }
        jobs[index].cancelRequested = nil
        revision = UUID()
    }

    mutating func checked(
        job: UUID, attempt: UUID, check: UUID, session: GuestShutdown.Session, result: Observation
    ) throws {
        let match = jobs.firstIndex {
            $0.id == job && $0.attempt == attempt && $0.check == check && $0.session == session
                && $0.state == .checking
        }

        guard let index = match, jobs[index].package == nil else { throw unavailable }
        if jobs[index].onlineTool != nil {
            // An existing installation may predate the interrupted update.
            jobs[index].state = .interrupted
            jobs[index].checkInconclusive = true
            switch result {
            case .installed(let version) where GuestDetails.isVersionText(version):
                jobs[index].onlineProblem = "Found \(version). Check the previous installation before retrying."
            case .absent:
                jobs[index].onlineProblem = "Not detected. Check for an open installer before retrying."
            default:
                jobs[index].onlineProblem = "Couldn’t verify. Check Guest before retrying."
            }
            revision = UUID()
            return
        }
        if jobs[index].firstLaunchCheck || jobs[index].xcodeAgreement != nil {
            let version: String
            let build: String
            let ready: Bool
            switch result {
            case .signedXcode(let installed, let current)
            where installed == jobs[index].expectedXcode && installed.isValid:
                version = installed.version
                build = installed.build
                ready = current
            case .xcode(let observedVersion, let observedBuild, let current)
            where jobs[index].expectedXcode == nil && jobs[index].firstLaunchCheck
                && GuestDetails.isVersionText(observedVersion) && GuestDetails.isVersionText(observedBuild):
                version = observedVersion
                build = observedBuild
                ready = current
            default:
                jobs[index].state = jobs[index].firstLaunchCheck ? .failed : .interrupted
                jobs[index].checkInconclusive = true
                if jobs[index].xcodeAgreement != nil, jobs[index].expectedXcode != nil {
                    jobs[index].progress?.phase = .failed
                    jobs[index].progress?.setupProblem = "Couldn’t verify this signed Xcode build. Check Guest."
                }
                revision = UUID()
                return
            }
            jobs[index].state = !ready && jobs[index].xcodeAgreement != nil ? .failed : .verified
            jobs[index].observedVersion = version
            jobs[index].observedBuild = build
            jobs[index].needsFirstLaunch = !ready
            if jobs[index].xcodeAgreement != nil {
                jobs[index].progress?.phase = ready ? .complete : .failed
                jobs[index].progress?.version = version
                jobs[index].progress?.build = build
                jobs[index].progress?.needsFirstLaunch = !ready
                jobs[index].progress?.setupProblem = ready ? nil : "Xcode still needs first-launch setup."
                revision = UUID()
                return
            }
            let xcodeJobs = jobs.indices.filter {
                jobs[$0].target.tool == .xcode && jobs[$0].xcodeAgreement == nil && jobs[$0].state == .verified
            }
            for i in xcodeJobs {
                let matches =
                    jobs[i].observedVersion == version && jobs[i].observedBuild == build
                    && (jobs[i].expectedXcode == nil || jobs[i].expectedXcode == jobs[index].expectedXcode)
                jobs[i].superseded = !matches
                if !matches { continue }
                if ready {
                    jobs[i].state = .verified
                    jobs[i].progress?.phase = .complete
                    jobs[i].progress?.setupProblem = nil
                }
                jobs[i].needsFirstLaunch = !ready
                jobs[i].progress?.needsFirstLaunch = !ready
            }
            revision = UUID()
            return
        }
        switch result {
        case .installed(let version) where version == jobs[index].target.version:
            jobs[index].state = .verified
            jobs[index].observedVersion = version
        case .absent, .installed:
            jobs[index].state = .failed
        case .unknown, .xcode, .signedXcode:
            jobs[index].state = .interrupted
            jobs[index].checkInconclusive = true
        }
        revision = UUID()
    }
}
