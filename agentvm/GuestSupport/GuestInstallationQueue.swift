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

        var title: String { [product, version].compactMap { $0 }.joined(separator: " ") }
    }

    struct Job: Codable, Equatable, Identifiable, Sendable {
        enum State: String, Codable, Sendable {
            case waiting, running, interrupted, checking, verified, failed, manual, canceled
        }

        let id: UUID
        var target: Target
        var media: GuestInstallerItem?
        var latestCompatible: Bool?
        let prerequisite: UUID?
        var state: State = .waiting
        var attempt: UUID?
        var check: UUID?
        var checkInconclusive: Bool?
        var boot: UUID?
        var session: GuestShutdown.Session?
        var observedVersion: String?
        var progress: GuestInstallerWire.Progress?

        var title: String {
            switch state {
            case .waiting: latestCompatible == true && media == nil ? "Latest Compatible · On startup" : "Queued"
            case .running: progress?.title ?? "Starting…"
            case .checking: "Checking installation…"
            case .interrupted:
                checkInconclusive == true
                    ? "Couldn’t verify. Check in Guest before retrying."
                    : "Interrupted. Check installation before retrying."
            case .verified: observedVersion.map { "Verified \($0)" } ?? "Verified"
            case .failed: "Installation not verified"
            case .manual: "Finish in Guest. Installation unverified."
            case .canceled: "Canceled"
            }
        }
    }

    enum Edit: Codable, Sendable {
        case add(GuestInstallerItem, after: UUID? = nil)
        case latestCodex(after: UUID? = nil)
        case pause(Bool)
        case move(UUID, earlier: Bool)
        case cancel(UUID)
        case check(UUID)
        case retry(UUID)
        case retryUnverified(UUID)
        case discard(UUID)
        case clearCompleted
    }

    enum Observation: Codable, Sendable {
        case installed(String)
        case absent
        case unknown
    }

    let vm: UUID
    private(set) var revision: UUID
    private(set) var jobs: [Job] = []
    private(set) var paused = false
    private(set) var shutdown: Shutdown?

    struct Shutdown: Codable, Equatable, Sendable {
        let boot: UUID
        let job: UUID
    }

    init(vm: UUID) {
        self.vm = vm
        revision = vm
    }

    var running: Job? { jobs.first { $0.state == .running || $0.state == .checking } }
    var waiting: [Job] { jobs.filter { $0.state == .waiting } }
    var canStartNow: Bool { !paused && running == nil && waiting.isEmpty }
    var next: Job? { canDispatch ? waiting.first { blocker(for: $0) == nil } : nil }
    private var canDispatch: Bool { !paused && running == nil }

    func blocker(for job: Job) -> Job? {
        guard let id = job.prerequisite else { return nil }
        return jobs.first { $0.id == id && $0.state != .verified }
    }

    mutating func edit(_ edit: Edit, revision expected: UUID) throws {
        guard expected == revision else { throw GuestDeveloperToolsError("The queue changed. Refresh and try again.") }
        switch edit {
        case .add(let item, let after):
            let pending: [Job.State] = [.waiting, .running, .checking, .interrupted]
            guard item.isValid, jobs.count < 40, after == nil || jobs.contains(where: { $0.id == after }),
                !jobs.contains(where: { $0.media == item && pending.contains($0.state) })
            else { throw GuestDeveloperToolsError("Check the selection, queue size and prerequisite.") }
            jobs.append(.init(id: UUID(), target: .init(item), media: item, prerequisite: after))
        case .latestCodex(let after):
            guard jobs.count < 40, after == nil || jobs.contains(where: { $0.id == after }),
                !waiting.contains(where: { $0.latestCompatible == true && $0.media == nil })
            else { throw unavailable }
            jobs.append(
                .init(
                    id: UUID(), target: .init(latest: .codex), media: nil, latestCompatible: true, prerequisite: after))
        case .pause(let value):
            paused = value
        case .move(let id, let earlier):
            let order = jobs.indices.filter { jobs[$0].state == .waiting }
            guard let position = order.firstIndex(where: { jobs[$0].id == id }) else { throw unavailable }
            let next = position + (earlier ? -1 : 1)
            guard order.indices.contains(next) else { throw unavailable }
            jobs.swapAt(order[position], order[next])
        case .cancel(let id):
            guard let index = jobs.firstIndex(where: { $0.id == id && $0.state == .waiting }) else {
                throw unavailable
            }
            jobs[index].state = .canceled
        case .check(let id):
            guard running == nil, let index = jobs.firstIndex(where: { $0.id == id && $0.state == .interrupted })
            else { throw unavailable }
            jobs[index].state = .checking
            jobs[index].session = nil
            jobs[index].checkInconclusive = nil
        case .retry(let id):
            guard let index = jobs.firstIndex(where: { $0.id == id && $0.state == .failed }) else {
                throw unavailable
            }
            reset(index)
        case .retryUnverified(let id):
            let match = jobs.firstIndex { $0.id == id && $0.state == .interrupted && $0.checkInconclusive == true }
            guard let index = match else { throw unavailable }
            reset(index)
        case .discard(let id):
            let removable: [Job.State] = [.failed, .manual, .interrupted]
            guard let index = jobs.firstIndex(where: { $0.id == id && removable.contains($0.state) }) else {
                throw unavailable
            }
            jobs[index].state = .canceled
        case .clearCompleted:
            let required = Set(jobs.compactMap(\.prerequisite))
            jobs.removeAll { ($0.state == .verified || $0.state == .canceled) && !required.contains($0.id) }
        }
        shutdown = nil
        revision = UUID()
    }

    mutating func schedule(_ edit: Edit, revision: UUID, shutdownBoot: UUID?) throws {
        guard canStartNow, jobs.allSatisfy({ $0.state == .verified || $0.state == .canceled }) else {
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
            job.state == .verified, job.boot == boot, job.session == session, job.progress?.phase == .complete,
            job.progress?.needsFirstLaunch != true, canStartNow
        else { return false }
        disarmShutdown(boot: boot)
        return true
    }

    mutating func resolveLatest(_ item: GuestInstallerItem?, revision expected: UUID) throws {
        guard expected == revision, let job = next, job.latestCompatible == true, job.media == nil,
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
        jobs[index].state = .waiting
        jobs[index].attempt = nil
        jobs[index].check = nil
        jobs[index].checkInconclusive = nil
        jobs[index].boot = nil
        jobs[index].session = nil
        jobs[index].progress = nil
        jobs[index].observedVersion = nil
    }

    mutating func claim(boot: UUID, session: GuestShutdown.Session, recovering: Bool = false) -> Job? {
        if let shutdown, shutdown.boot != boot { disarmShutdown(boot: shutdown.boot) }
        if let active = running {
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
            return jobs[index]
        }
        guard let next, next.media != nil, let index = jobs.firstIndex(where: { $0.id == next.id })
        else { return nil }
        jobs[index].state = .running
        jobs[index].boot = boot
        jobs[index].session = session
        jobs[index].attempt = UUID()
        revision = UUID()
        return jobs[index]
    }

    mutating func record(_ progress: GuestInstallerWire.Progress, session: GuestShutdown.Session) {
        let match = jobs.firstIndex {
            $0.state == .running && $0.attempt == progress.request && $0.session == session
        }
        guard let index = match else { return }
        jobs[index].progress = progress
        switch progress.phase {
        case .complete:
            jobs[index].observedVersion = progress.version
            jobs[index].state = .verified
            if progress.needsFirstLaunch == true { shutdown = nil }
        case .manual:
            jobs[index].state = .manual
            shutdown = nil
        case .failed:
            jobs[index].state = .interrupted
            shutdown = nil
        default: break
        }
        revision = UUID()
    }

    mutating func checked(
        job: UUID, attempt: UUID, check: UUID, session: GuestShutdown.Session, result: Observation
    ) throws {
        let match = jobs.firstIndex {
            $0.id == job && $0.attempt == attempt && $0.check == check && $0.session == session
                && $0.state == .checking
        }
        guard let index = match else { throw unavailable }
        switch result {
        case .installed(let version) where version == jobs[index].target.version:
            jobs[index].state = .verified
            jobs[index].observedVersion = version
        case .absent, .installed:
            jobs[index].state = .failed
        case .unknown:
            jobs[index].state = .interrupted
            jobs[index].checkInconclusive = true
        }
        revision = UUID()
    }
}
