import Foundation
import Testing

@testable import AgentVM

@MainActor
struct VMInstallationQueueTests {
    private let session = GuestShutdown.Session(guestBoot: UUID(), user: 501, app: UUID())
    private let item = GuestInstallerItem(
        id: String(repeating: "a", count: 64), name: "Codex.tar.gz", version: "1.2.3", bytes: 42)
    private let other = GuestInstallerItem(
        id: String(repeating: "b", count: 64), name: "Demo.app", version: "2.0", bytes: 50, kind: .app)

    @Test func missingAndChangedInstallersKeepTheSameRecoveryTarget() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = VMLibrary(root: root)
        try library.prepare()
        let store = VMInstallationQueueStore(library: library, vm: UUID())
        try FileManager.default.createDirectory(at: library.instance(store.vm), withIntermediateDirectories: false)
        let storage = VMInstallerStorage(catalog: .init(library: library), session: root.appending(path: "session"))
        try storage.prepare()
        let source = root.appending(path: "Proof.zip")
        try Data([0x50, 0x4b, 0x03, 0x04]).write(to: source)
        let item = try storage.catalog.importInstaller(source)
        let entry = try #require(try storage.catalog.entries().first)
        try FileManager.default.removeItem(at: entry.url)
        let service = VMInstallerService(
            storage: storage, current: { session }, queue: store, boot: UUID(), report: { _ in })
        _ = try service.editQueue(.install(item), revision: store.read().revision, session: session)
        let poll = GuestInstallerWire.Request(session: session, operation: .poll)
        for reason in [GuestInstallerWire.Progress.MediaFailure.unavailable, .changed] {
            guard case .install(let attempt, _) = await service.handle(poll) else {
                Issue.record("Expected installation")
                return
            }
            let prepare = GuestInstallerWire.Operation.prepare(request: attempt, item: item.id)
            guard case .failed = await service.handle(.init(session: session, operation: prepare)) else {
                Issue.record("Expected staging failure")
                return
            }
            let job = try #require(try store.read().jobs.first)
            #expect(job.state == .interrupted && job.progress?.mediaFailure == reason)
            #expect(job.title.contains(item.name) && job.title.contains(reason.message))
            let original = try store.read()
            #expect(!original.canReplace(job, with: item))
            _ = try service.editQueue(.check(job.id), revision: original.revision, session: session)
            guard case .check(let id, let current, let token, _) = await service.handle(poll) else {
                Issue.record("Expected readback")
                return
            }
            let result = GuestInstallerWire.Operation.checked(job: id, attempt: current, check: token, result: .unknown)
            _ = await service.handle(.init(session: session, operation: result))
            let queue = try store.read()
            let retry = try #require(queue.jobs.first)
            #expect(queue.canReplace(retry, with: item) && !queue.canReplace(job, with: item))
            if reason == .unavailable {
                try Data([0x50, 0x4b, 0x03, 0x04, 0x01]).write(to: entry.url)
                _ = try service.editQueue(.retryUnverified(id), revision: queue.revision, session: session)
            } else {
                let replacement = try #require(try storage.catalog.catalog().first)
                #expect(replacement.id != item.id)
                let stale = GuestInstallerWire.Operation.edit(
                    .replaceInstaller(id, replacement), revision: original.revision)
                guard case .failed = await service.handle(.init(session: session, operation: stale)) else {
                    Issue.record("A stale replacement was accepted.")
                    return
                }
                #expect(try store.read() == queue)
                let changed = try service.editQueue(
                    .replaceInstaller(id, replacement), revision: queue.revision, session: session)
                #expect(changed.jobs.count == 1 && changed.jobs.first?.id == id)
                #expect(changed.jobs.first?.media == replacement && changed.jobs.first?.progress == nil)
            }
        }
        await service.stop()
    }

    @Test func expiredOrReplacedChooserCannotResumeInstallation() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = VMLibrary(root: root)
        try library.prepare()
        let store = VMInstallationQueueStore(library: library, vm: UUID())
        try FileManager.default.createDirectory(at: library.instance(store.vm), withIntermediateDirectories: false)
        let storage = VMInstallerStorage(catalog: .init(library: library), session: root.appending(path: "session"))
        try storage.prepare()
        let source = root.appending(path: "Proof.zip")
        try Data([0x50, 0x4b, 0x03, 0x04]).write(to: source)
        let item = try storage.catalog.importInstaller(source)
        var current = session
        let service = VMInstallerService(
            storage: storage, current: { current }, queue: store, boot: UUID(), report: { _ in })
        _ = try service.editQueue(.install(item), revision: store.read().revision, session: session)
        let poll = GuestInstallerWire.Request(session: session, operation: .poll)
        guard case .install(let attempt, _) = await service.handle(poll) else {
            Issue.record("Expected installation")
            return
        }
        let prepare = GuestInstallerWire.Operation.prepare(request: attempt, item: item.id)
        guard case .ready = await service.handle(.init(session: session, operation: prepare)) else {
            Issue.record("Expected staged installer")
            return
        }
        for operation in [GuestInstallerWire.Operation.release(request: attempt), .attention(request: attempt)] {
            guard case .accepted = await service.handle(.init(session: session, operation: operation)) else {
                Issue.record("Expected active chooser")
                return
            }
        }
        let continuation = GuestInstallerWire.Operation.continuing(request: attempt)
        let stale = GuestInstallerWire.Request(session: session, operation: continuation)
        let wrong = GuestInstallerWire.Operation.continuing(request: UUID())
        guard case .failed = await service.handle(.init(session: session, operation: wrong)) else {
            Issue.record("Accepted another request")
            return
        }
        current = .init(guestBoot: session.guestBoot, user: session.user, app: UUID())
        service.observe(current)
        guard case .failed = await service.handle(stale) else {
            Issue.record("Accepted a stale chooser")
            return
        }
        #expect(try store.read().jobs.first?.state == .interrupted)
        await service.stop()
    }

    @Test func updateAllRespectsPinsAndExcludesAmbiguousAndUnmanagedOffers() throws {
        let check = GuestSoftwareInventory.Check(
            id: UUID(), session: session, system: .init(release: "26.1", build: "25B1"))
        let inventory = GuestSoftwareInventory(
            observedAt: Date(), entries: [.init(id: "codex", name: "Codex", version: "1.0.0", managed: true)],
            packages: .init(), check: check)
        let remote = GuestCodexOffer(version: "1.10.0", bytes: 50, digest: item.id)
        let ambiguous = VMSoftwareReview.offers(
            inventory: inventory, local: [item, item], remote: [], homebrew: nil)
        #expect(ambiguous.isEmpty)
        let offers = VMSoftwareReview.offers(
            inventory: inventory, local: [item], remote: [remote], homebrew: nil)
        #expect(offers.map(\.offered) == ["1.10.0", "1.2.3"])
        var review = VMSoftwareReview(
            inventory: inventory, check: check, queue: .init(vm: UUID()), offers: offers, issues: [], media: [item])
        #expect(review.automatic == Array(offers.prefix(1)))
        try review.queue.edit(.pinUpdate("codex", true), revision: review.queue.revision)
        #expect(review.automatic.isEmpty)
        #expect(throws: GuestDeveloperToolsError.self) {
            try review.queue.enqueueUpdates([offers[0]], inventory: inventory, revision: review.queue.revision)
        }
        try review.queue.edit(.pinUpdate("codex", false), revision: review.queue.revision)
        try review.queue.enqueueUpdates(review.automatic, inventory: inventory, revision: review.queue.revision)
        #expect(throws: GuestDeveloperToolsError.self) {
            try review.queue.edit(.pinUpdate("codex", true), revision: review.queue.revision)
        }
        let unmanaged = GuestSoftwareInventory(
            observedAt: Date(), entries: [.init(id: "codex", name: "Codex", version: "1.0.0")],
            packages: .init(), check: check)
        #expect(VMSoftwareReview.offers(inventory: unmanaged, local: [item], remote: [remote], homebrew: nil).isEmpty)
    }

    @Test func updateAllPreservesManualChoicesAndSkipsPinnedOrOfflineFormulae() throws {
        let system = VMGuestSystem(release: "26.1", build: "25B1")
        let target = VMGuestSystem(release: "26.2", build: "25C2")
        let check = GuestSoftwareInventory.Check(id: UUID(), session: session, system: system, systemOffers: [target])
        let request = GuestPackageRequest(ecosystem: .homebrew, name: "demo")
        var packages = GuestPackageTools.Snapshot(homebrew: true)
        packages.installed[request.identity] = "1.0"
        let inventory = GuestSoftwareInventory(
            observedAt: Date(), entries: [.init(id: "codex", name: "Codex", version: "1.0.0", managed: true)],
            packages: packages, check: check)
        let catalog = VMHomebrewCatalog.Snapshot(
            updated: Date(), entries: [.init(kind: .formula, name: "demo", version: "2.0", summary: "")])
        let offers = VMSoftwareReview.offers(inventory: inventory, local: [item], remote: [], homebrew: catalog)
        var review = VMSoftwareReview(
            inventory: inventory, check: check, queue: .init(vm: UUID()), offers: offers, issues: [], media: [item])
        let os = try #require(offers.first { $0.id == "macOS" })
        #expect(review.automatic.map(\.id) == ["codex", request.identity.id])
        #expect(review.addingAll(to: [os]).map(\.id) == ["macOS", "codex", request.identity.id])
        review.connected = false
        #expect(review.automatic.map(\.id) == ["codex"])
        review.connected = true
        try review.queue.edit(.pinUpdate("homebrew:default:dependency", true), revision: review.queue.revision)
        #expect(review.automatic.map(\.id) == ["codex"])
        try review.queue.edit(.pinUpdate("homebrew:default:dependency", false), revision: review.queue.revision)
        let formula = try #require(review.automatic.last)
        try review.queue.enqueueUpdates([formula], inventory: inventory, revision: review.queue.revision)
        #expect(review.queue.next(connected: false) == nil)
        var otherUser = review.queue
        let other = GuestShutdown.Session(guestBoot: session.guestBoot, user: 502, app: UUID())
        let wrongAccount = otherUser.claim(boot: UUID(), session: other)
        #expect(wrongAccount == nil && otherUser.jobs.first?.state == .failed)
        let claimed = review.queue.claim(boot: UUID(), session: session)
        let job = try #require(claimed)
        let attempt = try #require(job.attempt)
        var failed = review.queue
        try failed.finishPackage(
            job: job.id, attempt: attempt, check: nil, session: session, result: .problem(.failed))
        try failed.edit(.check(job.id), revision: failed.revision)
        let checking = failed.claim(boot: UUID(), session: session)
        let checkID = try #require(checking?.check)
        #expect(checking?.state == .checking && checking?.attempt == attempt)
        try failed.finishPackage(
            job: job.id, attempt: attempt, check: checkID, session: session, result: .installed("2.0"))
        #expect(failed.jobs.first?.state == .verified && !failed.hasUnverifiedUpdates)
        var canceled = review.queue
        try canceled.edit(.cancel(job.id), revision: canceled.revision)
        try canceled.finishPackage(
            job: job.id, attempt: attempt, check: nil, session: session, result: .problem(.canceled))
        try canceled.edit(.check(job.id), revision: canceled.revision)
        let rejected = canceled.claim(boot: UUID(), session: other)
        #expect(rejected == nil && canceled.hasUnverifiedUpdates)
        try review.queue.finishPackage(
            job: job.id, attempt: attempt, check: nil, session: session, result: .installed("2.1"))
        #expect(review.queue.jobs.first?.state == .interrupted)
    }

    @Test func reviewsOnlyNewerExactUpdatesAsOneBatch() throws {
        let offer = GuestCodexOffer(version: "1.10.0", bytes: 50, digest: item.id)
        let update = GuestSoftwareUpdate(installed: "1.9.0", source: .download(offer))
        let request = GuestPackageRequest(ecosystem: .python, name: "demo", environment: "one", version: "2.0")
        let python = GuestSoftwareUpdate(installed: "1.0", source: .python(request, interpreter: "3.13"))
        var packages = GuestPackageTools.Snapshot()
        packages.environments = [.init(name: "one", python: "3.13")]
        packages.installed[request.identity] = "1.0"
        var inventory = GuestSoftwareInventory(
            observedAt: Date(), entries: [.init(id: "codex", name: "Codex", version: "1.9.0", managed: true)],
            packages: packages,
            check: .init(id: UUID(), session: session, system: .init(release: "26.1", build: "25B1")))
        var queue = GuestInstallationQueue(vm: UUID())
        let revision = queue.revision
        #expect(!GuestSoftwareUpdate.newer("1.0.0", than: "1"))
        #expect(!GuestSoftwareUpdate.newer("2.0-beta", than: "1"))
        #expect(throws: GuestDeveloperToolsError.self) {
            try queue.enqueueUpdates([update, update], inventory: inventory, revision: revision)
        }
        inventory.packages?.incomplete = true
        #expect(throws: GuestDeveloperToolsError.self) {
            try queue.enqueueUpdates([update, python], inventory: inventory, revision: revision)
        }
        inventory.packages = packages
        inventory.packages?.installed[request.identity] = "1.1"
        #expect(throws: GuestDeveloperToolsError.self) {
            try queue.enqueueUpdates([update, python], inventory: inventory, revision: revision)
        }
        #expect(queue.jobs.isEmpty && queue.revision == revision)
        inventory.packages = packages
        try queue.enqueueUpdates([update, python], inventory: inventory, revision: revision)
        #expect(queue.jobs.first?.downloadPinned == true && queue.jobs.first?.offer == offer)
        #expect(queue.jobs.last?.prerequisite == queue.jobs.first?.id)
        #expect(queue.next?.update == update)
        #expect(throws: GuestDeveloperToolsError.self) {
            try queue.enqueueUpdates([python], inventory: inventory, revision: revision)
        }
    }

    @Test func runnerRequiresFreshUpdateEvidenceBeforeDispatch() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = VMLibrary(root: root)
        try library.prepare()
        let store = VMInstallationQueueStore(library: library, vm: UUID())
        let directory = library.instance(store.vm)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let storage = VMInstallerStorage(
            catalog: .init(library: library), session: directory.appending(path: "session"))
        try storage.prepare()
        var supported = false
        let service = VMInstallerService(
            storage: storage, current: { session }, queue: store, boot: UUID(),
            packagesSupported: { true }, updatesSupported: { supported }, networkConnected: { true }, report: { _ in })
        let request = GuestPackageRequest(ecosystem: .python, name: "demo", environment: "one", version: "2.0")
        let update = GuestSoftwareUpdate(installed: "1.0", source: .python(request, interpreter: "3.13"))
        var packages = GuestPackageTools.Snapshot()
        packages.environments = [.init(name: "one", python: "3.13")]
        packages.installed[request.identity] = "1.0"
        let poll = GuestInstallerWire.Request(session: session, operation: .poll)
        let review = UUID()
        #expect(!service.requestInventory(session: session, check: review))
        supported = true
        #expect(service.requestInventory(session: session, check: review))
        guard case .checkSystemUpdates(review) = await service.handle(poll) else {
            Issue.record("Missing review")
            return
        }
        let system = VMGuestSystem(release: "26.1", build: "25B1")
        let report = GuestInstallerWire.Operation.inventory(
            [], packages: packages, check: .init(id: review, session: session, system: system))
        let first = GuestInstallerWire.Request(session: session, operation: report)
        guard case .accepted = await service.handle(first) else {
            Issue.record("Missing inventory")
            return
        }
        let revision = try store.read().revision
        #expect(throws: AgentVMError.self) {
            try service.enqueueUpdates([update], session: session, check: UUID(), revision: revision)
        }
        try service.enqueueUpdates([update], session: session, check: review, revision: revision)
        #expect(throws: AgentVMError.self) {
            try service.enqueueUpdates([update], session: session, check: review, revision: revision)
        }
        supported = false
        guard case .failed = await service.handle(poll) else {
            Issue.record("An older Guest could claim the update")
            return
        }
        supported = true
        guard case .checkInventory(let challenge) = await service.handle(poll), challenge != review else {
            Issue.record("Missing dispatch check")
            return
        }
        guard case .failed = await service.handle(first) else {
            Issue.record("Replayed check accepted")
            return
        }
        packages.installed[request.identity] = "1.1"
        let changed = GuestInstallerWire.Operation.inventory(
            [], packages: packages, check: .init(id: challenge, session: session, system: system))
        _ = await service.handle(.init(session: session, operation: changed))
        guard case .accepted = await service.handle(poll) else {
            Issue.record("Dispatched a stale update")
            return
        }
        #expect(try store.read().jobs.first?.state == .failed)
        let failed = try store.read()
        let id = try #require(failed.jobs.first?.id)
        _ = try service.editQueue(.retry(id), revision: failed.revision, session: session)
        guard case .checkInventory = await service.handle(poll) else {
            Issue.record("Retry did not request a fresh check")
            return
        }
        _ = await service.handle(.init(session: session, operation: .inventoryFailed))
        guard case .accepted = await service.handle(poll) else {
            Issue.record("Failed check repeated or dispatched")
            return
        }
        #expect(try store.read().jobs.first?.state == .failed)
        _ = try service.editQueue(.cancel(id), revision: store.read().revision, session: session)
        let canceled = try store.read()
        #expect(!canceled.hasUnfinishedWork && !canceled.hasUnverifiedUpdates)
        let replacement = GuestSoftwareUpdate(installed: "1.1", source: update.source)
        let newCheck = UUID()
        #expect(service.requestInventory(session: session, check: newCheck))
        guard case .checkSystemUpdates(newCheck) = await service.handle(poll) else {
            Issue.record("Missing replacement review")
            return
        }
        let current = GuestInstallerWire.Operation.inventory(
            [], packages: packages, check: .init(id: newCheck, session: session, system: system))
        _ = await service.handle(.init(session: session, operation: current))
        try service.enqueueUpdates([replacement], session: session, check: newCheck, revision: canceled.revision)
        #expect(try store.read().next?.update == replacement)
    }

    @Test func runnerResumesGuidedUpdateOnceAfterGuestRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = VMLibrary(root: root)
        try library.prepare()
        let store = VMInstallationQueueStore(library: library, vm: UUID())
        let directory = library.instance(store.vm)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let storage = VMInstallerStorage(
            catalog: .init(library: library), session: directory.appending(path: "session"))
        try storage.prepare()
        var current = session
        let service = VMInstallerService(
            storage: storage, current: { current }, queue: store, boot: UUID(),
            updatesSupported: { true }, report: { _ in })
        let before = VMGuestSystem(release: "26.1", build: "25B1")
        let target = VMGuestSystem(release: "26.2", build: "25C2")
        let update = GuestSoftwareUpdate(installed: before.release, source: .macOS(from: before, to: target))
        let initial = GuestSoftwareInventory(
            observedAt: Date(), entries: [], packages: .init(),
            check: .init(id: UUID(), session: current, system: before))
        try store.update { try $0.enqueueUpdates([update], inventory: initial, revision: $0.revision) }
        let poll = GuestInstallerWire.Request(session: current, operation: .poll)
        guard case .checkInventory(let first) = await service.handle(poll) else {
            Issue.record("Missing preflight")
            return
        }
        let report = GuestInstallerWire.Operation.inventory(
            [], packages: .init(), check: .init(id: first, session: current, system: before))
        _ = await service.handle(.init(session: current, operation: report))
        _ = await service.handle(poll)
        #expect(try store.read().awaitingApproval != nil && !service.busy)
        current = .init(guestBoot: UUID(), user: current.user, app: UUID())
        service.observe(current)
        let resumed = GuestInstallerWire.Request(session: current, operation: .poll)
        guard case .checkInventory(let second) = await service.handle(resumed), second != first else {
            Issue.record("Missing restart check")
            return
        }
        let stale = GuestInstallerWire.Operation.inventory(
            [], packages: .init(), check: .init(id: second, session: current, system: before))
        _ = await service.handle(.init(session: current, operation: stale))
        _ = await service.handle(resumed)
        guard case .accepted = await service.handle(resumed) else {
            Issue.record("Repeated the restart check")
            return
        }
        let pending = try store.read()
        let id = try #require(pending.awaitingApproval?.id)
        _ = try service.editQueue(.check(id), revision: pending.revision, session: current)
        guard case .checkInventory(let third) = await service.handle(resumed), third != second else {
            Issue.record("Missing explicit recheck")
            return
        }
        let result = GuestInstallerWire.Operation.inventory(
            [], packages: .init(), check: .init(id: third, session: current, system: target))
        _ = await service.handle(.init(session: current, operation: result))
        _ = await service.handle(resumed)
        let final = try store.read()
        #expect(final.jobs.count == 1 && final.jobs.first?.state == .verified && !final.hasUnverifiedUpdates)
    }

    @Test func expiredPickerUsesCurrentCapabilityOnlyForTheSameGuestSession() {
        var selected = VMBoot(id: UUID(), networkConnected: false)
        let build = GuestBuild(identity: Data(repeating: 1, count: 20))
        selected.guestBuild = .init(session: session, installed: build, supportsInstallers: true, supportsQueue: true)
        selected.shutdownSession = session
        selected.lastGuestContact = -1
        selected.guestBuildObservedAt = -1
        #expect(selected.liveGuestBuild() == nil)
        var current = selected
        current.lastGuestContact = ProcessInfo.processInfo.systemUptime
        current.guestBuildObservedAt = current.lastGuestContact
        #expect(current.installerReport(matching: selected)?.supportsQueue == true)
        let replacement = GuestShutdown.Session(guestBoot: session.guestBoot, user: session.user, app: UUID())
        current.shutdownSession = replacement
        current.guestBuild = .init(session: replacement, installed: build, supportsInstallers: true)
        #expect(current.liveGuestBuild() != nil)
        #expect(current.installerReport(matching: selected) == nil)
        current.lastGuestContact = nil
        #expect(current.installerReport(matching: selected) == nil)
    }

    @Test func runningPickerRevalidatesTheSelectedSessionAndSignedWorker() throws {
        let build = GuestBuild(identity: Data(repeating: 1, count: 20), fingerprint: String(repeating: "a", count: 64))
        var selected = VMBoot(id: UUID(), networkConnected: false)
        selected.guestBuild = .init(
            session: session, installed: build, offered: build, supportsUpdate: true, supportsInstallers: true,
            supportsQueue: true, supportsXcodeSetup: true, supportsInstallerUpdate: true)
        selected.shutdownSession = session
        selected.guestUpdateControl = "proof"
        selected.lastGuestContact = -1
        selected.guestBuildObservedAt = -1
        var current = selected
        current.lastGuestContact = ProcessInfo.processInfo.systemUptime
        current.guestBuildObservedAt = current.lastGuestContact
        func check(_ boot: VMBoot?, product: GuestDeveloperTool? = .xcode) -> VMInstallerAvailability {
            .check(selected: selected, current: boot, product: product, online: false)
        }
        #expect(check(current) == .ready)
        #expect(check(nil).blocked)
        #expect(check(VMBoot(id: UUID(), networkConnected: false)).blocked)
        #expect(check(selected).message?.contains("reconnect") == true)
        current.guestBuildObservedAt = -1
        #expect(check(current).message?.contains("version unavailable") == true)
        current.guestBuildObservedAt = current.lastGuestContact
        var changed = current
        let replacement = GuestShutdown.Session(guestBoot: session.guestBoot, user: session.user, app: UUID())
        changed.guestBuild = .init(
            session: replacement, installed: build, offered: build, supportsInstallers: true, supportsQueue: true,
            supportsXcodeSetup: true)
        changed.shutdownSession = replacement
        #expect(check(changed).message?.contains("session changed") == true)
        current.guestBuild?.offered = .init(identity: Data(repeating: 2, count: 20), fingerprint: build.fingerprint)
        #expect(!current.canUpdateGuest)
        #expect(check(current).message?.contains("eligible") == true)
        #expect(!check(current).blocked)
        current.guestBuild?.supportsOnlineTools = true
        let offline = VMInstallerAvailability.check(selected: selected, current: current, product: .codex, online: true)
        #expect(offline.message?.contains("Start connected") == true)
        #expect(!offline.blocked)
        #expect(check(current, product: .codex) == .ready)
        #expect(check(current, product: nil) == .ready)
        current.guestBuild?.supportsInstallerUpdate = false
        #expect(check(current).blocked)
        current.guestBuild?.supportsXcodeSetup = false
        #expect(check(current).message?.contains("AgentVM Setup") == true)
        current.guestBuild?.offered?.fingerprint = String(repeating: "b", count: 64)
        #expect(current.canUpdateGuest)
        #expect(check(current).message?.contains("Update Guest") == true)
        current.guestUpdate = .reconnecting
        #expect(check(current).blocked)
    }

    @Test func pinsLatestSelectionAndOnlyShutsDownTheOriginalSuccessfulInstallationBoot() throws {
        var queue = GuestInstallationQueue(vm: UUID())
        let boot = UUID()
        try queue.schedule(.latestCodex(), revision: queue.revision, shutdownBoot: boot)
        let newer = GuestInstallerItem(
            id: String(repeating: "c", count: 64), name: "Codex.tar.gz", version: "1.10.0", bytes: 55)
        let latest = VMInstallerLibrary.latestCodex(in: [item, other, newer])
        #expect(latest == newer)
        #expect(VMInstallerLibrary.latestCodex(in: [newer, newer]) == nil)
        try queue.resolveLatest(latest, revision: queue.revision)
        let claimed = queue.claim(boot: boot, session: session)
        let attempt = try #require(claimed?.attempt)
        #expect(claimed?.media == newer)
        #expect(claimed?.target.version == "1.10.0")
        var restarted = queue
        _ = restarted.claim(boot: UUID(), session: session)
        #expect(restarted.shutdown == nil)
        var paused = queue
        try paused.edit(.pause(true), revision: paused.revision)
        try paused.edit(.pause(false), revision: paused.revision)
        #expect(paused.shutdown == nil)
        var incomplete = queue
        incomplete.record(
            .init(request: attempt, item: newer.id, phase: .complete, needsFirstLaunch: true), session: session)
        #expect(incomplete.shutdown == nil)
        queue.record(
            .init(request: attempt, item: newer.id, phase: .complete, version: "1.10.0"), session: session)
        let wrongBoot = queue.takeShutdown(boot: UUID(), session: session)
        #expect(!wrongBoot)
        let eligible = queue.takeShutdown(boot: boot, session: session)
        #expect(eligible)
        let duplicate = queue.takeShutdown(boot: boot, session: session)
        #expect(!duplicate)
    }

    @Test func missingLatestInstallerAndFailedLaunchCannotArmLaterShutdown() throws {
        var queue = GuestInstallationQueue(vm: UUID())
        let boot = UUID()
        try queue.schedule(.latestCodex(), revision: queue.revision, shutdownBoot: boot)
        var failedStart = queue
        failedStart.disarmShutdown(boot: boot)
        #expect(failedStart.shutdown == nil && failedStart.waiting.count == 1)
        try queue.resolveLatest(nil, revision: queue.revision)
        #expect(queue.shutdown == nil && queue.jobs[0].state == .failed)
        let automatic = queue.claim(boot: boot, session: session)
        #expect(automatic == nil)
    }

    @Test func approvedXcodeNeedsReadinessAndCanResumeWithoutAnArchive() throws {
        let xcode = GuestInstallerItem(
            id: String(repeating: "c", count: 64), name: "Xcode.xip", version: nil, bytes: 55, kind: .xcode)
        let installed = GuestXcodeBuild(version: "27.3", build: "27C47", codeHash: String(repeating: "e", count: 40))
        let boot = UUID()
        var queue = GuestInstallationQueue(vm: UUID())
        try queue.schedule(.install(xcode), revision: queue.revision, shutdownBoot: boot)
        let claimed = queue.claim(boot: boot, session: session)
        let job = try #require(claimed)
        #expect(job.xcodeAgreement == xcode.id)
        let attempt = try #require(job.attempt)
        var unready = queue
        unready.record(
            .init(
                request: attempt, item: xcode.id, phase: .complete, version: installed.version,
                build: installed.build, needsFirstLaunch: true), session: session)
        #expect(unready.jobs.first?.state == .interrupted && unready.shutdown == nil)
        queue.record(
            .init(
                request: attempt, item: xcode.id, phase: .failed, xcodeBuild: installed,
                setupProblem: "Setup incomplete"), session: session)
        #expect(queue.firstLaunchJob?.id == job.id && queue.shutdown == nil)
        try queue.edit(.add(other, after: job.id), revision: queue.revision)
        #expect(queue.next == nil)
        var dismissed = queue
        try dismissed.edit(.discard(job.id), revision: dismissed.revision)
        try dismissed.edit(.checkXcode, revision: dismissed.revision)
        let result = dismissed.claim(boot: boot, session: session)
        let check = try #require(result)
        try dismissed.checked(
            job: check.id, attempt: try #require(check.attempt), check: try #require(check.check),
            session: session, result: .xcode(version: installed.version, build: installed.build, ready: true))
        #expect(dismissed.jobs.first?.state == .canceled && dismissed.next == nil)
        #expect(throws: GuestDeveloperToolsError.self) { try queue.edit(.retry(job.id), revision: queue.revision) }
        try queue.edit(.finishXcode(job.id), revision: queue.revision)
        #expect(queue.firstLaunchJob?.id == job.id)
        let resumed = queue.claim(boot: boot, session: session)
        let retry = try #require(resumed)
        #expect(retry.id == job.id && retry.attempt != attempt && retry.resumeXcode == installed)
        var interrupted = queue
        let recovered = interrupted.claim(boot: UUID(), session: session)
        let recovery = try #require(recovered)
        try interrupted.checked(
            job: recovery.id, attempt: try #require(recovery.attempt), check: try #require(recovery.check),
            session: session, result: .signedXcode(installed, ready: false))
        #expect(interrupted.jobs.first?.state == .failed && interrupted.next == nil)
        try interrupted.edit(.finishXcode(job.id), revision: interrupted.revision)
        #expect(interrupted.next?.resumeXcode == installed)
        var canceled = queue
        canceled.record(
            .init(request: try #require(retry.attempt), item: xcode.id, phase: .failed), session: session)
        #expect(canceled.firstLaunchJob?.id == job.id)
        try canceled.edit(.finishXcode(job.id), revision: canceled.revision)
        #expect(canceled.next?.resumeXcode == installed)
        queue.record(
            .init(
                request: try #require(retry.attempt), item: xcode.id, phase: .complete,
                version: installed.version, build: installed.build, needsFirstLaunch: false,
                xcodeBuild: installed), session: session)
        #expect(queue.firstLaunchJob == nil && queue.next?.media == other)
        #expect(queue.jobs.first?.state == .verified)
        var probe = queue
        try probe.edit(.checkXcode, revision: probe.revision)
        let requested = try #require(probe.jobs.last)
        try probe.edit(.move(requested.id, earlier: true), revision: probe.revision)
        let dispatched = probe.claim(boot: boot, session: session)
        let readiness = try #require(dispatched)
        #expect(readiness.expectedXcode == installed)
        try probe.checked(
            job: readiness.id, attempt: try #require(readiness.attempt), check: try #require(readiness.check),
            session: session, result: .signedXcode(installed, ready: true))
        #expect(probe.firstLaunchJob == nil && probe.jobs.first?.superseded != true)
        #expect(probe.next?.media == other)
    }

    @Test func interruptedXcodeRecheckTargetsOnlyTheOriginalSignedAttempt() throws {
        let installed = GuestXcodeBuild(version: "27.3", build: "27C47", codeHash: String(repeating: "e", count: 40))
        let boot = UUID()
        var queue = GuestInstallationQueue(vm: UUID())
        for digest in ["a", "b"] {
            let item = GuestInstallerItem(
                id: String(repeating: digest, count: 64), name: "Xcode.xip", version: nil, bytes: 55, kind: .xcode)
            try queue.edit(.install(item), revision: queue.revision)
            let claimed = queue.claim(boot: boot, session: session)
            let job = try #require(claimed)
            let attempt = try #require(job.attempt)
            #expect(job.xcodeSetupSummary == "Installing…")
            queue.record(
                .init(request: attempt, item: item.id, phase: .verifying, xcodeBuild: installed, xcodeStep: .checking),
                session: session)
            let checkpoint = try #require(queue.running)
            #expect(checkpoint.xcodeSetupSummary == "27.3 (27C47)")
            #expect(checkpoint.expectedXcode == installed && queue.firstLaunchJob?.id != checkpoint.id)
            queue.record(.init(request: attempt, item: item.id, phase: .failed), session: session)
        }
        let original = try #require(queue.jobs.first)
        let otherAttempt = try #require(queue.jobs.last)
        #expect(original.expectedXcode == installed && original.needsFirstLaunch == true)
        try queue.edit(.add(other, after: original.id), revision: queue.revision)
        let hashMismatch = GuestXcodeBuild(
            version: installed.version, build: installed.build, codeHash: String(repeating: "c", count: 40))
        for result in [
            GuestInstallationQueue.Observation.signedXcode(hashMismatch, ready: true),
            .xcode(version: installed.version, build: installed.build, ready: true),
            .signedXcode(installed, ready: false),
            .signedXcode(installed, ready: true),
        ] {
            let open = if case .signedXcode(_, ready: false) = result { true } else { false }
            try queue.edit(open ? .openXcodeForSetup : .checkXcode, revision: queue.revision)
            let claimed = queue.claim(boot: boot, session: session)
            let check = try #require(claimed)
            let attempt = try #require(check.attempt)
            let token = try #require(check.check)
            #expect((check.launchForSetup == true) == open)
            let repeated = queue.claim(boot: boot, session: session)
            #expect(repeated?.launchForSetup != true && repeated?.check == token)
            #expect(check.id == original.id && attempt == original.attempt && queue.jobs.count == 3)
            #expect(throws: GuestDeveloperToolsError.self) {
                try queue.checked(job: original.id, attempt: attempt, check: UUID(), session: session, result: result)
            }
            try queue.checked(job: original.id, attempt: attempt, check: token, session: session, result: result)
            #expect(queue.jobs[1] == otherAttempt)
            if case .signedXcode(installed, ready: true) = result {
                #expect(queue.jobs[0].state == .verified && queue.jobs[0].progress?.phase == .complete)
                #expect(queue.next?.media == other && queue.firstLaunchJob?.id == otherAttempt.id)
            } else {
                #expect(queue.next == nil && queue.firstLaunchJob?.id == original.id)
                if case .signedXcode(hashMismatch, ready: true) = result {
                    #expect(queue.jobs[0].state == .interrupted && queue.jobs[0].expectedXcode == installed)
                }
            }
        }
    }

    @Test func checksXcodeWithoutMediaAndResolvesOnlyTheMatchingBuild() throws {
        var queue = GuestInstallationQueue(vm: UUID())
        let boot = UUID()
        let xcode = GuestInstallerItem(
            id: String(repeating: "c", count: 64), name: "Xcode.xip", version: nil, bytes: 55, kind: .xcode)
        try queue.edit(.add(xcode), revision: queue.revision)
        let install = queue.claim(boot: boot, session: session)
        let job = try #require(install)
        #expect(job.xcodeAgreement == nil)
        let attempt = try #require(job.attempt)
        queue.record(
            .init(
                request: attempt, item: xcode.id, phase: .complete, version: "27.3", build: "27C47",
                needsFirstLaunch: true), session: session)
        try queue.edit(.add(other, after: job.id), revision: queue.revision)
        #expect(queue.next == nil)
        for result in [
            GuestInstallationQueue.Observation.unknown, .xcode(version: "27.3", build: "27C48", ready: true),
            .xcode(version: "27.3", build: "27C47", ready: false), .xcode(version: "27.3", build: "27C47", ready: true),
        ] {
            try queue.edit(.checkXcode, revision: queue.revision)
            let claimed = queue.claim(boot: boot, session: session)
            let check = try #require(claimed)
            #expect(check.media == nil && check.firstLaunchCheck)
            try queue.checked(
                job: check.id, attempt: try #require(check.attempt), check: try #require(check.check),
                session: session, result: result)
            if case .xcode("27.3", "27C47", true) = result {
                #expect(queue.jobs.first?.needsFirstLaunch == false)
                #expect(queue.next?.media == other)
                #expect(queue.firstLaunchJob == nil)
            } else {
                #expect(queue.jobs.first?.needsFirstLaunch == true)
                #expect(queue.next == nil)
            }
            if case .xcode("27.3", "27C48", true) = result {
                #expect(queue.firstLaunchJob == nil)
                #expect(queue.jobs.first?.superseded == true)
                var dismissed = queue
                try dismissed.edit(.discard(job.id), revision: dismissed.revision)
                #expect(dismissed.jobs.first?.state == .canceled)
                #expect(dismissed.next == nil)
            }
        }
        try queue.edit(.checkXcode, revision: queue.revision)
        let recheck = try #require(queue.waiting.last)
        try queue.edit(.move(recheck.id, earlier: true), revision: queue.revision)
        let pending = queue.claim(boot: boot, session: session)
        let check = try #require(pending)
        try queue.checked(
            job: check.id, attempt: try #require(check.attempt), check: try #require(check.check),
            session: session, result: .xcode(version: "27.3", build: "27C47", ready: false))
        #expect(queue.firstLaunchJob?.id == job.id)
        #expect(queue.next == nil)
        try queue.edit(.openXcodeForSetup, revision: queue.revision)
        let launch = try #require(queue.waiting.last)
        try queue.edit(.cancel(launch.id), revision: queue.revision)
        #expect(queue.next == nil && queue.firstLaunchJob?.id == job.id)
    }

    @Test func neverLaunchesXcodeTwiceForTheSameRequest() throws {
        var queue = GuestInstallationQueue(vm: UUID())
        let boot = UUID()
        try queue.edit(.openXcodeForSetup, revision: queue.revision)
        let first = queue.claim(boot: boot, session: session)
        #expect(first?.launchForSetup == true)
        let repeated = queue.claim(boot: boot, session: session)
        #expect(repeated?.launchForSetup == nil && repeated?.check == first?.check)
        let restarted = queue.claim(boot: UUID(), session: session)
        #expect(restarted?.launchForSetup == nil && restarted?.check != first?.check)
    }

    @Test func queuePresentationPrioritizesActiveAndUnresolvedWorkWithoutReorderingJobs() throws {
        var queue = GuestInstallationQueue(vm: UUID())
        let boot = UUID()
        try queue.edit(.add(item), revision: queue.revision)
        let firstClaim = queue.claim(boot: boot, session: session)
        let first = try #require(firstClaim)
        let attempt = try #require(first.attempt)
        queue.record(.init(request: attempt, item: item.id, phase: .complete, version: item.version), session: session)
        try queue.edit(.add(other), revision: queue.revision)
        let secondClaim = queue.claim(boot: boot, session: session)
        let second = try #require(secondClaim)
        let failed = try #require(second.attempt)
        queue.record(.init(request: failed, item: other.id, phase: .failed), session: session)
        try queue.edit(.add(item), revision: queue.revision)
        let activeClaim = queue.claim(boot: boot, session: session)
        let active = try #require(activeClaim)
        try queue.edit(.installOnline(.commandLineTools, after: active.id), revision: queue.revision)
        let waiting = try #require(queue.jobs.last)
        let display = queue.display
        #expect(display.jobs.map(\.id) == [active.id, second.id, waiting.id, first.id])
        #expect(queue.jobs.map(\.id) == [first.id, second.id, active.id, waiting.id])
        #expect(display.title == "Installation Queue · 1 active · 1 needs attention · 1 waiting · 1 past")
        try queue.edit(.discard(second.id), revision: queue.revision)
        #expect(queue.display.attention.isEmpty)
        #expect(queue.display.jobs.map(\.id) == [active.id, waiting.id, first.id])
    }

    @Test func keepsPauseAndChecksInterruptedWorkBeforeDispatchingAnotherJob() throws {
        var queue = GuestInstallationQueue(vm: UUID())
        let boot = UUID()
        try queue.edit(.add(item), revision: queue.revision)
        let first = try #require(queue.jobs.first)
        try queue.edit(.add(other, after: first.id), revision: queue.revision)
        let claimed = queue.claim(boot: boot, session: session)
        let running = try #require(claimed)
        let attempt = try #require(running.attempt)
        #expect(attempt != first.id)
        let duplicate = queue.claim(boot: boot, session: session)
        #expect(duplicate == nil)
        try queue.edit(.pause(true), revision: queue.revision)
        let saved = try JSONEncoder().encode(queue)
        var restored = try JSONDecoder().decode(GuestInstallationQueue.self, from: saved)
        let restarted = GuestShutdown.Session(guestBoot: UUID(), user: 501, app: UUID())
        let nextBoot = UUID()
        let recovery = restored.claim(boot: nextBoot, session: restarted)
        let check = try #require(recovery)
        #expect(check.state == .checking && check.id == first.id && check.attempt == attempt)
        let token = try #require(check.check)
        let repeated = restored.claim(boot: nextBoot, session: restarted)
        #expect(repeated == check)
        #expect(throws: GuestDeveloperToolsError.self) {
            try restored.checked(
                job: first.id, attempt: attempt, check: token, session: session, result: .installed("1.2.3"))
        }
        try restored.checked(
            job: first.id, attempt: attempt, check: token, session: restarted, result: .installed("1.2.3"))
        #expect(restored.jobs.first?.state == .verified)
        let paused = restored.claim(boot: nextBoot, session: restarted)
        #expect(paused == nil)
        try restored.edit(.clearCompleted, revision: restored.revision)
        #expect(restored.jobs.count == 2)
        try restored.edit(.pause(false), revision: restored.revision)
        let resumed = restored.claim(boot: nextBoot, session: restarted)
        #expect(resumed?.media == other)
    }

    @Test func blocksOnlyDependentsAndRejectsStaleResultsAfterRetry() throws {
        var queue = GuestInstallationQueue(vm: UUID())
        let boot = UUID()
        try queue.edit(.add(item), revision: queue.revision)
        let first = try #require(queue.jobs.first)
        try queue.edit(.add(other, after: first.id), revision: queue.revision)
        let third = GuestInstallerItem(
            id: String(repeating: "c", count: 64), name: "Independent.app", version: "2.1", bytes: 55, kind: .app)
        try queue.edit(.add(third), revision: queue.revision)
        let claimed = queue.claim(boot: boot, session: session)
        let original = try #require(claimed?.attempt)
        queue.record(.init(request: original, item: item.id, phase: .failed), session: session)
        #expect(throws: GuestDeveloperToolsError.self) {
            try queue.edit(.retry(first.id), revision: queue.revision)
        }
        try queue.edit(.check(first.id), revision: queue.revision)
        let check = queue.claim(boot: boot, session: session)
        #expect(check?.state == .checking)
        let token = try #require(check?.check)
        try queue.checked(job: first.id, attempt: original, check: token, session: session, result: .installed("1.2.2"))
        #expect(queue.blocker(for: queue.jobs[1])?.id == first.id)
        let next = queue.claim(boot: boot, session: session)
        let independent = try #require(next)
        #expect(independent.media == third)
        queue.record(
            .init(request: try #require(independent.attempt), item: third.id, phase: .complete), session: session)
        try queue.edit(.retry(first.id), revision: queue.revision)
        let retry = queue.claim(boot: boot, session: session)
        let retried = try #require(retry)
        #expect(retried.attempt != original && retried.id == first.id)
        queue.record(.init(request: original, item: item.id, phase: .complete), session: session)
        #expect(queue.running == retried)
        #expect(throws: GuestDeveloperToolsError.self) {
            try queue.edit(.cancel(first.id), revision: queue.revision)
        }
    }

    @Test func storesIndependentQueuesAndRejectsStaleEditsAndCopiedState() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = VMLibrary(root: root)
        try library.prepare()
        let one = VMInstallationQueueStore(library: library, vm: UUID())
        let two = VMInstallationQueueStore(library: library, vm: UUID())
        for vm in [one.vm, two.vm] {
            try FileManager.default.createDirectory(at: library.instance(vm), withIntermediateDirectories: false)
        }
        let revision = try one.read().revision
        try one.update { try $0.edit(.add(item), revision: revision) }
        #expect(throws: GuestDeveloperToolsError.self) {
            try one.update { try $0.edit(.add(other), revision: revision) }
        }
        try one.update { try $0.edit(.add(other), revision: $0.revision) }
        let jobs = try one.read().jobs
        try one.update { try $0.edit(.move(jobs[1].id, earlier: true), revision: $0.revision) }
        try one.update { try $0.edit(.cancel(jobs[0].id), revision: $0.revision) }
        #expect(try one.read().waiting.map(\.media) == [other])
        #expect(try two.read().jobs.isEmpty)
        let path = "installation-queue.json"
        try FileManager.default.copyItem(
            at: library.instance(one.vm).appending(path: path), to: library.instance(two.vm).appending(path: path))
        #expect(throws: AgentVMError.self) { try two.read() }
    }

    @Test func explicitRecoveryIgnoresObsoleteCheckAndRequiresApprovalForUnknownResults() throws {
        var queue = GuestInstallationQueue(vm: UUID())
        let boot = UUID()
        try queue.edit(.add(other), revision: queue.revision)
        let claimed = queue.claim(boot: boot, session: session)
        let job = try #require(claimed)
        let attempt = try #require(job.attempt)
        queue.record(.init(request: attempt, item: other.id, phase: .failed), session: session)
        try queue.edit(.check(job.id), revision: queue.revision)
        let first = queue.claim(boot: boot, session: session)
        let token = try #require(first?.check)
        try queue.checked(job: job.id, attempt: attempt, check: token, session: session, result: .unknown)
        #expect(queue.jobs[0].checkInconclusive == true)
        try queue.edit(.check(job.id), revision: queue.revision)
        let second = queue.claim(boot: boot, session: session)
        #expect(second?.check != token)
        #expect(throws: GuestDeveloperToolsError.self) {
            try queue.checked(job: job.id, attempt: attempt, check: token, session: session, result: .absent)
        }
        let next = try #require(second?.check)
        try queue.checked(job: job.id, attempt: attempt, check: next, session: session, result: .unknown)
        try queue.edit(.retryUnverified(job.id), revision: queue.revision)
        #expect(queue.waiting.count == 1)
    }

    @Test func requiredManualHandoffAndXcodeRecoveryKeepDependentJobIDs() throws {
        var draft = GuestInstallationQueue(vm: UUID())
        let package = GuestInstallerItem(
            id: String(repeating: "c", count: 64), name: "Example.pkg", version: nil, bytes: 42, kind: .pkg)
        let archive = GuestInstallerItem(
            id: String(repeating: "d", count: 64), name: "Xcode.xip", version: nil, bytes: 42, kind: .xcode)
        try draft.edit(.install(package), revision: draft.revision)
        try draft.edit(.install(archive, after: draft.jobs.first?.id), revision: draft.revision)
        try draft.edit(.installOnline(.codex, after: draft.jobs.last?.id), revision: draft.revision)
        var queue = try draft.initialQueue(for: UUID())
        let boot = UUID()
        let manualClaim = queue.claim(boot: boot, session: session)
        let manual = try #require(manualClaim)
        let handoff = GuestInstallerWire.Progress(
            request: try #require(manual.attempt), item: package.id, phase: .manual)
        queue.record(handoff, session: session)
        #expect(queue.next == nil)
        try queue.edit(.confirmManual(manual.id), revision: queue.revision)
        let archiveClaim = queue.claim(boot: boot, session: session)
        let xcode = try #require(archiveClaim)
        let attempt = try #require(xcode.attempt)
        queue.record(.init(request: attempt, item: archive.id, phase: .failed), session: session)
        try queue.edit(.check(xcode.id), revision: queue.revision)
        let readback = queue.claim(boot: boot, session: session)
        let check = try #require(readback?.check)
        try queue.checked(job: xcode.id, attempt: attempt, check: check, session: session, result: .absent)
        let replacement = GuestInstallerItem(
            id: String(repeating: "e", count: 64), name: "Xcode-new.xip", version: nil, bytes: 52, kind: .xcode)
        #expect(queue.replacements(for: replacement).map(\.id) == [xcode.id])
        try queue.edit(.replaceInstaller(xcode.id, replacement), revision: queue.revision)
        #expect(queue.next?.id == xcode.id && queue.next?.xcodeAgreement == replacement.id)
        #expect(queue.jobs.last?.prerequisite == xcode.id && queue.setupJobs?.contains(xcode.id) == true)
        #expect(queue.next?.attempt == nil && queue.next?.media == replacement)
        let secondClaim = queue.claim(boot: boot, session: session)
        let secondAttempt = try #require(secondClaim?.attempt)
        let installed = GuestXcodeBuild(version: "27.3", build: "27C47", codeHash: String(repeating: "e", count: 40))
        let failure = GuestInstallerWire.Progress(
            request: secondAttempt, item: replacement.id, phase: .failed, xcodeBuild: installed)
        queue.record(failure, session: session)
        #expect(queue.replacements(for: archive).isEmpty)
        try queue.edit(.finishXcode(xcode.id), revision: queue.revision)
        let resumed = queue.claim(boot: boot, session: session)
        let resumeAttempt = try #require(resumed?.attempt)
        queue.record(.init(request: resumeAttempt, item: replacement.id, phase: .failed), session: session)
        try queue.edit(.check(xcode.id), revision: queue.revision)
        let missing = queue.claim(boot: boot, session: session)
        let missingCheck = try #require(missing?.check)
        try queue.checked(
            job: xcode.id, attempt: resumeAttempt, check: missingCheck, session: session, result: .unknown)
        try queue.edit(.replaceInstaller(xcode.id, archive), revision: queue.revision)
        #expect(queue.next?.expectedXcode == nil && queue.next?.xcodeAgreement == archive.id)
        #expect(queue.next?.id == xcode.id && queue.jobs.last?.prerequisite == xcode.id)
    }

    @Test(arguments: [false, true])
    func dedicatedInstallShutdownRequiresExplicitApprovalInEitherNetworkState(connected: Bool) throws {
        for requested in [false, true] {
            let boot = UUID()
            var queue = GuestInstallationQueue(vm: UUID())
            let edit: GuestInstallationQueue.Edit = connected ? .installOnline(.codex) : .install(item)
            let schedule = VMRuntime.ScheduledInstallation(
                edit: edit, revision: queue.revision, shutDownWhenFinished: requested)
            try schedule.validate(connected: connected, guestCommands: false)
            if requested {
                #expect(throws: AgentVMError.self) {
                    try schedule.validate(connected: connected, guestCommands: true)
                }
            }
            try queue.schedule(edit, revision: schedule.revision, shutdownBoot: requested ? boot : nil)
            let claimed = queue.claim(boot: boot, session: session, connected: connected)
            let job = try #require(claimed)
            let attempt = try #require(job.attempt)
            let beforeCompletion = queue.takeShutdown(boot: boot, session: session)
            #expect(!beforeCompletion)
            if connected {
                try queue.finishOnline(
                    job: job.id, attempt: attempt, session: session, result: .init(tool: .codex, version: "1.2.3"))
            } else {
                let progress = GuestInstallerWire.Progress(
                    request: attempt, item: item.id, phase: .complete, version: item.version)
                queue.record(progress, session: session)
            }
            let wrongBoot = queue.takeShutdown(boot: UUID(), session: session)
            let shutdown = queue.takeShutdown(boot: boot, session: session)
            let replay = queue.takeShutdown(boot: boot, session: session)
            #expect(!wrongBoot && shutdown == requested && !replay)
        }
    }

    @Test func missingMatchingWorkerOnlyBlocksJobsRequiringIt() throws {
        var queue = GuestInstallationQueue(vm: UUID())
        try queue.edit(.installOnline(.commandLineTools), revision: queue.revision)
        let worker = try #require(queue.jobs.first)
        try queue.edit(.latestCodex(), revision: queue.revision)
        #expect(queue.installerJob(connected: true) == worker.id)
        #expect(queue.installerJob(connected: false) == nil)
        try queue.resolveLatest(item, revision: queue.revision, workerAvailable: false)
        let boot = UUID()
        let allowed = queue.claim(boot: boot, session: session, workerAvailable: false)
        #expect(allowed?.media == item)
        let attempt = try #require(allowed?.attempt)
        queue.record(.init(request: attempt, item: item.id, phase: .complete, version: item.version), session: session)
        let blocked = queue.claim(boot: boot, session: session, workerAvailable: false)
        #expect(blocked == nil && queue.jobs.first?.attempt == nil)
        try queue.edit(.pause(true), revision: queue.revision)
        #expect(queue.installerJob(connected: true) == nil)
        try queue.edit(.pause(false), revision: queue.revision)
        try queue.edit(.cancel(worker.id), revision: queue.revision)
        #expect(queue.installerJob(connected: true) == nil)
    }

    @Test func onlineToolsWaitForNetworkingAndOnlyBlockDependents() throws {
        var queue = GuestInstallationQueue(vm: UUID())
        let boot = UUID()
        #expect(throws: GuestDeveloperToolsError.self) {
            try queue.edit(.installOnline(.xcode), revision: queue.revision)
        }
        try queue.edit(.installOnline(.commandLineTools), revision: queue.revision)
        let clt = try #require(queue.jobs.first)
        try queue.edit(.installOnline(.homebrew, after: clt.id), revision: queue.revision)
        try queue.edit(.latestCodex(), revision: queue.revision)
        let latest = try #require(queue.next(connected: false))
        #expect(latest.target.tool == .codex)
        try queue.resolveLatest(item, revision: queue.revision, connected: false)
        let localClaim = queue.claim(boot: boot, session: session, connected: false)
        let local = try #require(localClaim)
        #expect(local.media == item)
        let attempt = try #require(local.attempt)
        queue.record(.init(request: attempt, item: item.id, phase: .complete, version: item.version), session: session)
        #expect(queue.claim(boot: boot, session: session, connected: false) == nil)
        let onlineClaim = queue.claim(boot: boot, session: session, connected: true)
        let online = try #require(onlineClaim)
        #expect(online.id == clt.id && online.media == nil)
        let active = try #require(online.attempt)
        #expect(throws: GuestDeveloperToolsError.self) {
            try queue.finishOnline(
                job: clt.id, attempt: active, session: session, result: .init(tool: .codex, version: "1"))
        }
        try queue.finishOnline(
            job: clt.id, attempt: active, session: session, result: .init(tool: .commandLineTools, version: "27.3"))
        #expect(queue.next(connected: true)?.onlineTool == .homebrew)
        #expect(queue.next(connected: false) == nil)
    }

    @Test func runnerDispatchesOnlineOnlyOnceAndRejectsStaleResults() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = VMLibrary(root: root)
        try library.prepare()
        let store = VMInstallationQueueStore(library: library, vm: UUID())
        try FileManager.default.createDirectory(at: library.instance(store.vm), withIntermediateDirectories: false)
        let storage = VMInstallerStorage(catalog: .init(library: library), session: root.appending(path: "session"))
        try storage.prepare()
        var connected = false
        var supported = false
        var notices: [UUID] = []
        let service = VMInstallerService(
            storage: storage, current: { session }, queue: store, boot: UUID(),
            onlineToolsSupported: { supported }, networkConnected: { connected },
            packageAttention: { notices = $0.map(\.id) }, report: { _ in })
        let edit = GuestInstallationQueue.Edit.installOnline(.homebrew)
        let revision = try store.read().revision
        #expect(throws: AgentVMError.self) {
            try service.editQueue(edit, revision: revision, session: session)
        }
        supported = true
        let queued = try service.editQueue(edit, revision: revision, session: session)
        let job = try #require(queued.jobs.first)
        let poll = GuestInstallerWire.Request(session: session, operation: .poll)
        guard case .accepted = await service.handle(poll) else {
            Issue.record("The offline VM received an online job.")
            return
        }
        connected = true
        guard case .online(let id, let attempt, let tool) = await service.handle(poll) else {
            Issue.record("Expected an online job after connecting.")
            return
        }
        #expect(id == job.id && tool == .homebrew && notices == [id] && service.busy)
        let directory = storage.setup.appending(path: "installers/\(attempt.uuidString)")
        let manifest = try GuestDeveloperToolsJob.read(from: directory, id: attempt).job
        #expect(manifest.matchesOnline(job: id, tool: tool))
        #expect(!manifest.matchesOnline(job: UUID(), tool: tool))
        #expect(!manifest.matchesOnline(job: id, tool: .codex))
        #expect(throws: GuestDeveloperToolsError.self) { try GuestDeveloperToolsJob.read(from: directory, id: UUID()) }
        var forged = manifest
        forged.usesSavedAdministrator = true
        #expect(!forged.isValid)
        let result = GuestInstallerWire.Operation.onlineResult(
            job: id, attempt: attempt, result: .init(tool: tool, version: "7.0.4"))
        let reply = GuestInstallerWire.Request(session: session, operation: result)
        guard case .accepted = await service.handle(reply), case .failed = await service.handle(reply) else {
            Issue.record("The result should only be accepted once.")
            return
        }
        #expect(!service.busy && notices.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        #expect(try store.read().jobs.first?.observedVersion == "7.0.4")
        await service.stop()
    }

    @Test func interruptedOnlineWorkRequiresReadbackAndExplicitRetry() throws {
        var queue = GuestInstallationQueue(vm: UUID())
        try queue.edit(.installOnline(.homebrew), revision: queue.revision)
        let initial = queue.claim(boot: UUID(), session: session)
        let first = try #require(initial)
        let attempt = try #require(first.attempt)
        let replacement = GuestShutdown.Session(guestBoot: session.guestBoot, user: session.user, app: UUID())
        let recovery = queue.claim(boot: UUID(), session: replacement)
        let readback = try #require(recovery)
        let check = try #require(readback.check)
        #expect(readback.state == .checking && readback.attempt == attempt)
        #expect(throws: GuestDeveloperToolsError.self) {
            try queue.finishOnline(
                job: first.id, attempt: attempt, session: session, result: .init(tool: .homebrew, version: "7.0.4"))
        }
        try queue.checked(
            job: first.id, attempt: attempt, check: check, session: replacement, result: .installed("7.0.4"))
        #expect(queue.jobs.first?.state == .interrupted && queue.jobs.first?.checkInconclusive == true)
        #expect(queue.claim(boot: UUID(), session: replacement) == nil)
        try queue.edit(.retryUnverified(first.id), revision: queue.revision)
        let retried = queue.claim(boot: UUID(), session: replacement)
        let retry = try #require(retried)
        #expect(retry.id == first.id && retry.attempt != attempt && retry.onlineTool == .homebrew)
        #expect(retry.media == nil)
    }

    @Test(arguments: [false, true])
    func localHomebrewDispatchPreservesNetworkChoice(connected: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = VMLibrary(root: root)
        try library.prepare()
        let store = VMInstallationQueueStore(library: library, vm: UUID())
        try FileManager.default.createDirectory(at: library.instance(store.vm), withIntermediateDirectories: false)
        let storage = VMInstallerStorage(catalog: .init(library: library), session: root.appending(path: "session"))
        try storage.prepare()
        let source = root.appending(path: "renamed.pkg")
        try Data("xar!fixture".utf8).write(to: source)
        let item = try storage.catalog.importInstaller(source, tool: .homebrew)
        var compatible = true
        var current = session
        var progress: GuestInstallerWire.Progress?
        let service = VMInstallerService(
            storage: storage, current: { current }, queue: store, boot: UUID(),
            networkConnected: { connected }, workerAvailable: { compatible }, report: { progress = $0 })
        let revision = try store.read().revision
        if connected {
            _ = try service.editQueue(.install(item), revision: revision, session: session)
        } else {
            let edit = GuestInstallerWire.Operation.edit(.install(item), revision: revision)
            guard case .queue = await service.handle(.init(session: session, operation: edit)) else {
                Issue.record("Guest request did not queue")
                return
            }
        }
        let poll = GuestInstallerWire.Request(session: session, operation: .poll)
        guard case .install(let attempt, let selected) = await service.handle(poll), selected == item else {
            Issue.record("Expected the same local installer with either network setting.")
            return
        }
        let prepare = GuestInstallerWire.Operation.prepare(request: attempt, item: item.id)
        guard case .ready(let media) = await service.handle(.init(session: session, operation: prepare)) else {
            Issue.record("Local Homebrew did not stage.")
            return
        }
        let folder = storage.setup.appending(path: "installers/\(attempt.uuidString)")
        let request = try GuestDeveloperToolsJob.read(from: folder, id: attempt)
        let job = request.job
        #expect(media.matches(job) && !job.needsNetwork && job.includesHomebrew)
        #expect(job.nativeSession == session && job.usesSavedAdministrator == nil)
        #expect(try store.read().running?.attempt == attempt)
        let status = GuestInstallerWire.Operation.checkNativeInstall(request: attempt, manifest: request.digest)
        let lookup = GuestInstallerWire.Request(session: session, operation: status)
        guard case .failed = await service.handle(lookup) else {
            Issue.record("The request had not reached native approval")
            return
        }
        let attention = GuestInstallerWire.Operation.attention(request: attempt)
        _ = await service.handle(.init(session: session, operation: attention))
        #expect(progress?.approvalTool == .homebrew && progress?.title == "Approve Homebrew in Guest.")
        let snapshot = try store.read()
        for _ in 0..<2 {
            guard case .accepted = await service.handle(lookup) else {
                Issue.record("Expected only read-only status")
                return
            }
        }
        #expect(try store.read() == snapshot && progress?.phase == .attention)
        let wrong = GuestInstallerWire.Operation.checkNativeInstall(request: attempt, manifest: item.id)
        guard case .failed = await service.handle(.init(session: session, operation: wrong)) else {
            Issue.record("A different digest passed")
            return
        }
        compatible = false
        guard case .failed = await service.handle(lookup) else {
            Issue.record("A changed Guest build passed")
            return
        }
        compatible = true
        if connected {
            current = .init(guestBoot: session.guestBoot, user: session.user, app: UUID())
            service.observe(current)
        } else {
            _ = await service.handle(.init(session: session, operation: .release(request: attempt)))
        }
        guard case .failed = await service.handle(lookup) else {
            Issue.record("A stale request passed")
            return
        }
        await service.stop()
    }

    @Test(arguments: ["retry", "recheck", "dismiss"])
    func approvedXcodeWaitsForCompatibleGuestAndRetriesWithoutMedia(_ action: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = VMLibrary(root: root)
        try library.prepare()
        let store = VMInstallationQueueStore(library: library, vm: UUID())
        try FileManager.default.createDirectory(at: library.instance(store.vm), withIntermediateDirectories: false)
        let storage = VMInstallerStorage(catalog: .init(library: library), session: root.appending(path: "session"))
        try storage.prepare()
        try storage.catalog.prepare()
        let source = storage.catalog.directory.appending(path: "Xcode.xip")
        try Data([1, 2, 3]).write(to: source)
        let xcode = try #require(try storage.catalog.catalog().first)
        try store.update { try $0.edit(.install(xcode), revision: $0.revision) }
        let package = GuestPackageRequest(ecosystem: .homebrew, name: "jq")
        let parent = try #require(try store.read().jobs.first)
        try store.update { try $0.edit(.addPackage(package, after: parent.id), revision: $0.revision) }
        var compatible = false
        var firstLaunch: UUID?
        var progress: GuestInstallerWire.Progress?
        let service = VMInstallerService(
            storage: storage, current: { session }, queue: store, boot: UUID(),
            xcodeSetupSupported: { compatible }, packagesSupported: { true },
            firstLaunch: { firstLaunch = $0 }, report: { progress = $0 },
            clearProgress: { if progress?.request == $0 { progress = nil } })
        let poll = GuestInstallerWire.Request(session: session, operation: .poll)
        guard case .failed = await service.handle(poll) else {
            Issue.record("The legacy Guest received a managed Xcode installation.")
            return
        }
        #expect(try store.read().waiting.count == 2)
        compatible = true
        guard case .install(let attempt, let selected) = await service.handle(poll), selected == xcode else {
            Issue.record("The current Guest did not receive the selected archive.")
            return
        }
        let prepare = GuestInstallerWire.Operation.prepare(request: attempt, item: xcode.id)
        guard case .ready(let media) = await service.handle(.init(session: session, operation: prepare)) else {
            Issue.record("The approved archive did not stage.")
            return
        }
        #expect(media.xcodeAgreement == media.digest)
        let installed = GuestXcodeBuild(version: "27.3", build: "27C47", codeHash: String(repeating: "e", count: 40))
        let staged = storage.setup.appending(path: "installers").appending(path: attempt.uuidString)
        let request = try GuestDeveloperToolsJob.read(from: staged, id: attempt)
        let status = GuestInstallerWire.Operation.checkNativeInstall(request: attempt, manifest: request.digest)
        let preparation = GuestInstallerWire.Operation.attention(request: attempt, preparingXcode: true)
        _ = await service.handle(.init(session: session, operation: preparation))
        #expect(progress?.title == "Preparing the Xcode archive in Guest…")
        #expect(try store.read().display.active.count == 1)
        let approval = GuestInstallerWire.Operation.attention(request: attempt, preparingXcode: false)
        _ = await service.handle(.init(session: session, operation: approval))
        #expect(progress?.title == "Approve Xcode in Guest.")
        _ = await service.handle(.init(session: session, operation: .continuing(request: attempt)))
        for step in [GuestXcodeSetup.Step.checking, .agreement, .components, .verifying] {
            let checkpoint = GuestInstallerWire.Operation.xcodeInstalled(request: attempt, build: installed, step: step)
            guard case .accepted = await service.handle(.init(session: session, operation: checkpoint)),
                case .accepted = await service.handle(.init(session: session, operation: status))
            else { throw AgentVMError("Expected a current, approved Xcode installation.") }
            #expect(progress?.title == step.title && progress?.xcodeBuild == installed)
            #expect(try store.read().running?.expectedXcode == installed && firstLaunch == nil)
        }
        let different = GuestXcodeBuild(version: "27.3", build: "27C48", codeHash: installed.codeHash)
        let changed = GuestInstallerWire.Operation.xcodeInstalled(request: attempt, build: different)
        guard case .failed = await service.handle(.init(session: session, operation: changed)) else {
            throw AgentVMError("A changed signed build passed the original checkpoint.")
        }
        _ = await service.handle(.init(session: session, operation: .release(request: attempt)))
        let failed = GuestInstallerWire.Operation.finish(
            request: attempt, version: nil, xcodeBuild: installed, setupProblem: "Components failed.")
        _ = await service.handle(.init(session: session, operation: failed))
        let original = try #require(try store.read().jobs.first)
        #expect(original.state == .failed && original.needsFirstLaunch == true)
        #expect(firstLaunch == original.id)
        #expect(try store.read().next == nil)
        try FileManager.default.removeItem(at: source)
        let pending = try store.read()
        #expect(progress?.setupProblem == "Components failed.")
        if action == "dismiss" {
            _ = try service.editQueue(.discard(original.id), revision: pending.revision, session: session)
            #expect(firstLaunch == nil && progress == nil)
            #expect(try store.read().next == nil)
            return
        }
        if action == "recheck" {
            _ = try service.editQueue(.checkXcode, revision: pending.revision, session: session)
            guard case .checkXcode(let job, let attempt, let check, false, let expected) = await service.handle(poll)
            else { throw AgentVMError("Expected a read-only Xcode check.") }
            #expect(expected == installed)
            let result = GuestInstallerWire.Operation.checked(
                job: job, attempt: attempt, check: check, result: .signedXcode(installed, ready: true))
            _ = await service.handle(.init(session: session, operation: result))
            #expect(firstLaunch == nil && progress?.phase == .complete && progress?.setupProblem == nil)
            #expect(try store.read().next?.package == package)
            return
        }
        _ = try service.editQueue(.finishXcode(original.id), revision: pending.revision, session: session)
        #expect(firstLaunch == original.id)
        guard case .install(let retry, _) = await service.handle(poll) else {
            Issue.record("The setup retry was not dispatched.")
            return
        }
        let action = GuestInstallerWire.Operation.prepare(request: retry, item: xcode.id)
        guard case .ready(let resumed) = await service.handle(.init(session: session, operation: action)) else {
            Issue.record("The setup retry required the original archive.")
            return
        }
        let folder = storage.setup.appending(path: "installers").appending(path: retry.uuidString)
        let manifest = try GuestDeveloperToolsJob.read(from: folder, id: retry).job
        #expect(resumed.matches(manifest) && manifest.resumeXcode == installed)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [GuestDeveloperToolsJob.filename])
        _ = await service.handle(.init(session: session, operation: .release(request: retry)))
        let ready = GuestInstallerWire.Operation.finish(
            request: retry, version: installed.version, build: installed.build, xcodeBuild: installed)
        _ = await service.handle(.init(session: session, operation: ready))
        #expect(firstLaunch == nil)
        guard case .package(let work) = await service.handle(poll) else {
            Issue.record("The dependent package did not start after signed Xcode readiness.")
            return
        }
        #expect(work.request == package && work.check == nil)
    }

    @Test func legacyPollCannotClaimAndLostRecoveryReplyIsRedelivered() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = VMLibrary(root: root)
        try library.prepare()
        let store = VMInstallationQueueStore(library: library, vm: UUID())
        try FileManager.default.createDirectory(at: library.instance(store.vm), withIntermediateDirectories: false)
        let storage = VMInstallerStorage(catalog: .init(library: library), session: root.appending(path: "session"))
        try storage.prepare()
        try store.update { try $0.edit(.add(item), revision: $0.revision) }
        var compatible = false
        let service = VMInstallerService(
            storage: storage, current: { session }, queue: store, boot: UUID(),
            queueSupported: { compatible }, report: { _ in })
        let poll = GuestInstallerWire.Request(session: session, operation: .poll)
        guard case .accepted = await service.handle(poll) else {
            Issue.record("An older Guest received a queued installation.")
            return
        }
        #expect(try store.read().waiting.count == 1)
        compatible = true
        guard case .install(let attempt, _) = await service.handle(poll) else {
            Issue.record("The compatible Guest did not receive the job.")
            return
        }
        let restarted = VMInstallerService(
            storage: storage, current: { session }, queue: store, boot: UUID(), report: { _ in })
        guard case .check(let job, let original, let check, _) = await restarted.handle(poll),
            case .check(_, _, let repeated, _) = await restarted.handle(poll)
        else {
            Issue.record("The restarted runner did not reoffer a lost check.")
            return
        }
        #expect(original == attempt && check == repeated)
        let result = GuestInstallerWire.Operation.checked(
            job: job, attempt: attempt, check: check, result: .installed("1.2.3"))
        guard case .accepted = await restarted.handle(.init(session: session, operation: result)) else {
            Issue.record("Could not save the recovered result.")
            return
        }
        #expect(try store.read().jobs.first?.state == .verified)
    }

    @Test func dismissKeepsAConfirmedManualPrerequisiteSatisfied() throws {
        var queue = GuestInstallationQueue(vm: UUID())
        let package = GuestInstallerItem(
            id: String(repeating: "c", count: 64), name: "Example.pkg", version: nil, bytes: 42, kind: .pkg)
        try queue.edit(.install(package), revision: queue.revision)
        let claim = queue.claim(boot: UUID(), session: session)
        let manual = try #require(claim)
        try queue.edit(.installOnline(.codex, after: manual.id), revision: queue.revision)
        try queue.edit(.pause(true), revision: queue.revision)
        queue.record(.init(request: try #require(manual.attempt), item: package.id, phase: .manual), session: session)
        try queue.edit(.confirmManual(manual.id), revision: queue.revision)
        try queue.edit(.discard(manual.id), revision: queue.revision)
        #expect(!queue.visibleJobs.contains { $0.id == manual.id })
        try queue.edit(.pause(false), revision: queue.revision)
        #expect(queue.next?.onlineTool == .codex)
    }

    @Test func dismissHidesTheFailedPackageButKeepsItsPrerequisite() throws {
        var queue = GuestInstallationQueue(vm: UUID())
        let request = GuestPackageRequest(ecosystem: .homebrew, name: "chatgpt")
        try queue.edit(.addPackage(request), revision: queue.revision)
        let claim = queue.claim(boot: UUID(), session: session)
        let job = try #require(claim)
        try queue.finishPackage(
            job: job.id, attempt: try #require(job.attempt), check: nil, session: session, result: .problem(.failed))
        let dependent = GuestPackageRequest(ecosystem: .homebrew, name: "jq")
        try queue.edit(.addPackage(dependent, after: job.id), revision: queue.revision)
        try queue.edit(.discard(job.id), revision: queue.revision)
        let reopened = try JSONDecoder().decode(GuestInstallationQueue.self, from: JSONEncoder().encode(queue))
        #expect(reopened.visibleJobs.map(\.package) == [dependent])
        try queue.edit(.clearCompleted, revision: queue.revision)
        let waiting = try #require(queue.waiting.first)
        #expect(queue.blocker(for: waiting)?.id == job.id)
        #expect(queue.next == nil)
        try queue.edit(.cancel(waiting.id), revision: queue.revision)
        #expect(queue.visibleJobs.first?.state == .canceled)
        try queue.edit(.clearCompleted, revision: queue.revision)
        try queue.edit(.clearCompleted, revision: queue.revision)
        #expect(queue.jobs.isEmpty)
    }

    @Test func packageCancellationWaitsForReceiptAndRecoveryRejectsStaleAttempts() throws {
        var queue = GuestInstallationQueue(vm: UUID())
        let boot = UUID()
        let one = GuestPackageRequest(ecosystem: .python, name: "Demo.Pkg", environment: "one", version: "1.0")
        let two = GuestPackageRequest(ecosystem: .python, name: "demo-pkg", environment: "two", version: "2.0")
        try queue.edit(.addPackage(one), revision: queue.revision)
        #expect(throws: GuestDeveloperToolsError.self) {
            try queue.edit(.addPackage(one), revision: queue.revision)
        }
        try queue.edit(.addPackage(two), revision: queue.revision)
        let firstClaim = queue.claim(boot: boot, session: session)
        let first = try #require(firstClaim)
        let attempt = try #require(first.attempt)
        try queue.edit(.cancel(first.id), revision: queue.revision)
        #expect(queue.running?.cancelRequested == true)
        #expect(queue.next == nil)
        try queue.finishPackage(
            job: first.id, attempt: attempt, check: nil, session: session, result: .problem(.canceled))
        #expect(queue.jobs.first?.state == .canceled)
        let secondClaim = queue.claim(boot: boot, session: session)
        let second = try #require(secondClaim)
        let original = try #require(second.attempt)
        let replacement = GuestShutdown.Session(guestBoot: session.guestBoot, user: session.user, app: UUID())
        let recovery = queue.claim(boot: boot, session: replacement)
        let check = try #require(recovery?.check)
        #expect(throws: GuestDeveloperToolsError.self) {
            try queue.finishPackage(
                job: second.id, attempt: original, check: nil, session: session, result: .installed("2.0"))
        }
        try queue.finishPackage(
            job: second.id, attempt: original, check: check, session: replacement, result: .installed("1.0"))
        #expect(queue.jobs.last?.state == .interrupted)
        #expect(queue.jobs.last?.observedVersion == nil)
        try queue.edit(.retryUnverified(second.id), revision: queue.revision)
        let retryClaim = queue.claim(boot: boot, session: replacement)
        let retry = try #require(retryClaim)
        #expect(retry.package == two && retry.packageRetry == true)
        let next = try #require(retry.attempt)
        try queue.finishPackage(
            job: second.id, attempt: next, check: nil, session: replacement, result: .installed("2.0.0"))
        #expect(queue.jobs.last?.state == .verified && queue.jobs.last?.observedVersion == "2.0.0")
        #expect(queue.jobs.last?.package?.version == "2.0")
    }

    @Test func packageDispatchRequiresNewCapabilityAndRecoversWithoutReinstalling() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = VMLibrary(root: root)
        try library.prepare()
        let store = VMInstallationQueueStore(library: library, vm: UUID())
        try FileManager.default.createDirectory(at: library.instance(store.vm), withIntermediateDirectories: false)
        let storage = VMInstallerStorage(catalog: .init(library: library), session: root.appending(path: "session"))
        let request = GuestPackageRequest(ecosystem: .homebrew, name: "jq")
        var supported = false
        var current = session
        let service = VMInstallerService(
            storage: storage, current: { current }, queue: store, boot: UUID(),
            packagesSupported: { supported }, report: { _ in })
        let edit = GuestInstallationQueue.Edit.addPackage(request)
        let revision = try store.read().revision
        #expect(throws: AgentVMError.self) {
            try service.editQueue(edit, revision: revision, session: session)
        }
        try store.update { try $0.edit(edit, revision: revision) }
        let poll = GuestInstallerWire.Request(session: session, operation: .poll)
        guard case .accepted = await service.handle(poll) else {
            Issue.record("An older Guest received a package job.")
            return
        }
        supported = true
        guard case .package(let work) = await service.handle(poll), work.check == nil else {
            Issue.record("Expected a single dispatch.")
            return
        }
        #expect(service.busy)
        current = GuestShutdown.Session(guestBoot: session.guestBoot, user: session.user, app: UUID())
        supported = false
        service.observe(current)
        let persisted = try store.read()
        #expect(!service.busy && persisted.running?.id == work.job)
        supported = true
        let replacement = GuestInstallerWire.Request(session: current, operation: .poll)
        guard case .package(let readback) = await service.handle(replacement), let check = readback.check
        else {
            Issue.record("Expected a single dispatch and a read-only recovery.")
            return
        }
        #expect(!work.network && service.busy && work.job == readback.job)
        let result = GuestInstallerWire.Operation.packageResult(
            job: work.job, attempt: work.attempt, check: check, result: .installed("1.8.1"))
        guard case .accepted = await service.handle(.init(session: current, operation: result)) else {
            Issue.record("The package receipt was rejected.")
            return
        }
        #expect(!service.busy)
        #expect(try store.read().jobs.first?.state == .verified)
        #expect(try VMInstallationQueueStore(library: library, vm: UUID()).read().jobs.isEmpty)
    }

    @Test func olderGuestCannotInstallOrRecoverACaskAsAFormula() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = VMLibrary(root: root)
        try library.prepare()
        let store = VMInstallationQueueStore(library: library, vm: UUID())
        try FileManager.default.createDirectory(at: library.instance(store.vm), withIntermediateDirectories: false)
        let storage = VMInstallerStorage(catalog: .init(library: library), session: root.appending(path: "session"))
        let edit = GuestInstallationQueue.Edit.addPackage(.init(ecosystem: .homebrew, name: "chatgpt", kind: .cask))
        let catalog = VMHomebrewCatalog(library: library)
        let entries: [GuestHomebrewSearch.Entry] = [
            .init(kind: .formula, name: "jq", version: "1.8.1", summary: "JSON"),
            .init(kind: .cask, name: "chatgpt", version: "1.0", summary: "ChatGPT"),
        ]
        try catalog.publish(.init(updated: Date(), entries: entries))
        var supported = false
        var current = session
        let service = VMInstallerService(
            storage: storage, current: { current }, queue: store, boot: UUID(),
            packagesSupported: { true }, homebrewSearchSupported: { supported }, report: { _ in })
        let revision = try store.read().revision
        #expect(throws: AgentVMError.self) {
            try service.editQueue(edit, revision: revision, session: session)
        }
        supported = true
        let first = try service.editQueue(.latestCodex(), revision: revision, session: session)
        _ = try service.editQueue(edit, revision: first.revision, session: session)
        let poll = GuestInstallerWire.Request(session: session, operation: .poll)
        supported = false
        guard case .failed = await service.handle(poll) else {
            Issue.record("Cask dispatched to old Guest.")
            return
        }
        #expect(try store.read().jobs.map(\.state) == [.failed, .waiting])
        supported = true
        guard case .package(let work) = await service.handle(poll), work.request.identity.kind == .cask else {
            Issue.record("Expected a cask job.")
            return
        }
        current = GuestShutdown.Session(guestBoot: session.guestBoot, user: session.user, app: UUID())
        service.observe(current)
        supported = false
        let replacement = GuestInstallerWire.Request(session: current, operation: .poll)
        guard case .failed = await service.handle(replacement) else {
            Issue.record("Old Guest received a cask readback.")
            return
        }
        supported = true
        guard case .package(let check) = await service.handle(replacement) else {
            Issue.record("Expected a read-only cask check.")
            return
        }
        #expect(check.check != nil && check.request == work.request)
        await service.stop()
    }

    @Test func offlineHomebrewChecksOnceThenWaitsWithoutBlockingOtherWork() throws {
        var queue = GuestInstallationQueue(vm: UUID())
        let request = GuestPackageRequest(ecosystem: .homebrew, name: "chatgpt", kind: .cask)
        try queue.edit(.addPackage(request), revision: queue.revision)
        let boot = UUID()
        let claim = queue.claim(boot: boot, session: session, connected: false)
        let job = try #require(claim)
        try queue.finishPackage(
            job: job.id, attempt: try #require(job.attempt), check: nil, session: session, result: .problem(.network))
        #expect(queue.waiting.first?.packageProblem == .network)
        #expect(queue.next(connected: false) == nil)
        let python = GuestPackageRequest(ecosystem: .python, name: "demo", environment: "docs")
        try queue.edit(.addPackage(python), revision: queue.revision)
        #expect(queue.next(connected: false)?.package == python)
        let resumed = queue.claim(boot: boot, session: session, connected: true)
        #expect(resumed?.id == job.id && resumed?.attempt != job.attempt)
        #expect(resumed?.package == request && resumed?.packageProblem == nil)
    }

    @Test func missingPythonAllowsFirstCreationAfterRetry() throws {
        var queue = GuestInstallationQueue(vm: UUID())
        let request = GuestPackageRequest(
            ecosystem: .python, name: "demo", environment: "docs", createEnvironment: true)
        try queue.edit(.addPackage(request), revision: queue.revision)
        let boot = UUID()
        let claimed = queue.claim(boot: boot, session: session)
        let job = try #require(claimed)
        let attempt = try #require(job.attempt)
        try queue.finishPackage(
            job: job.id, attempt: attempt, check: nil, session: session, result: .problem(.pythonMissing))
        try queue.edit(.retry(job.id), revision: queue.revision)
        let retried = queue.claim(boot: boot, session: session)
        #expect(retried?.packageRetry == false && retried?.package == request)
    }
}
