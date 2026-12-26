import Foundation
import Testing

@testable import AgentVM

@MainActor
struct VMCodexDownloadTests {
    @MainActor private final class TransferState {
        var transfers = 0
        var proceed = false
        var session = GuestShutdown.Session(guestBoot: UUID(), user: 501, app: UUID())
    }

    @Test func acceptsOnlyStableExactPublicPackages() throws {
        let offer = GuestCodexOffer(version: "1.2.3", bytes: 120, digest: String(repeating: "a", count: 64))
        let asset: [String: Any] = [
            "name": GuestCodexReleaseArchive.filename, "size": offer.bytes, "digest": "sha256:" + offer.digest,
            "browser_download_url": VMCodexReleases.url(offer).absoluteString,
        ]
        let release: [String: Any] = [
            "tag_name": "rust-v1.2.3", "draft": false, "prerelease": false, "assets": [asset],
        ]
        let data = try JSONSerialization.data(withJSONObject: release)
        #expect(try VMCodexReleases.decode(data, exact: "1.2.3") == [offer])
        #expect(GuestCodexChoices.selection(for: nil, offers: [offer], allowsLatest: true) == "latest")
        #expect(GuestCodexChoices.selection(for: offer.version, offers: [offer], allowsLatest: true) == offer.id)
        #expect(GuestCodexChoices.selection(for: "1.2.4", offers: [offer], allowsLatest: true) == nil)
        #expect(throws: AgentVMError.self) { try VMCodexReleases.decode(data, exact: "1.2.4") }
        let variants: [[String: Any]] = [
            ["draft": true], ["prerelease": true], ["tag_name": "rust-v1.2.3-beta"],
            ["assets": [asset, asset]], ["assets": [asset.merging(["digest": "sha256:bad"]) { _, new in new }]],
            ["assets": [asset.merging(["browser_download_url": "https://example.invalid/file"]) { _, new in new }]],
        ]
        for change in variants {
            let invalid = try JSONSerialization.data(withJSONObject: release.merging(change) { _, new in new })
            #expect(throws: AgentVMError.self) { try VMCodexReleases.decode(invalid, exact: "1.2.3") }
        }
    }

    @Test func keepsResolvedSelectionAcrossRetryAndRejectsUnapprovedSizeIncrease() throws {
        let approved = GuestCodexOffer(version: "1.2.3", bytes: 120, digest: String(repeating: "a", count: 64))
        let newer = GuestCodexOffer(version: "1.2.4", bytes: 119, digest: String(repeating: "b", count: 64))
        let larger = GuestCodexOffer(version: "1.2.5", bytes: 121, digest: String(repeating: "c", count: 64))
        let session = GuestShutdown.Session(guestBoot: UUID(), user: 501, app: UUID())
        var queue = GuestInstallationQueue(vm: UUID())
        let boot = UUID()
        try queue.edit(.downloadCodex(approved, latest: true), revision: queue.revision)
        var needingApproval = queue
        let original = try #require(needingApproval.jobs.first)
        needingApproval.failSelection(original, message: "Larger release", needsApproval: true)
        #expect(throws: GuestDeveloperToolsError.self) {
            try needingApproval.edit(.retry(original.id), revision: needingApproval.revision)
        }
        try needingApproval.edit(.approveDownload(original.id, larger), revision: needingApproval.revision)
        #expect(needingApproval.jobs.first?.id == original.id)
        #expect(needingApproval.jobs.first?.offer == larger && needingApproval.jobs.first?.downloadPinned == true)
        var exact = GuestInstallationQueue(vm: UUID())
        try exact.edit(.downloadCodex(approved, latest: false), revision: exact.revision)
        #expect(throws: GuestDeveloperToolsError.self) {
            try exact.beginDownload(newer, revision: exact.revision, boot: boot, session: session)
        }
        #expect(throws: GuestDeveloperToolsError.self) {
            try queue.beginDownload(larger, revision: queue.revision, boot: boot, session: session)
        }
        let job = try queue.beginDownload(newer, revision: queue.revision, boot: boot, session: session)
        #expect(job.offer == newer && job.downloadPinned == true)
        let orphan = queue.claim(boot: boot, session: session, recovering: true)
        #expect(orphan == nil && queue.jobs.first?.state == .failed)
        try queue.edit(.retry(job.id), revision: queue.revision)
        #expect(throws: GuestDeveloperToolsError.self) {
            try queue.beginDownload(approved, revision: queue.revision, boot: boot, session: session)
        }
        let retried = try queue.beginDownload(newer, revision: queue.revision, boot: boot, session: session)
        #expect(retried.attempt != job.attempt && retried.offer == job.offer)
        let item = GuestInstallerItem(
            id: newer.digest, name: GuestCodexReleaseArchive.filename, version: newer.version, bytes: newer.bytes)
        queue.finishDownload(retried, item: item, error: nil)
        let replacement = GuestShutdown.Session(guestBoot: session.guestBoot, user: 501, app: UUID())
        let stopped = queue.claim(boot: boot, session: replacement)
        #expect(stopped == nil && queue.jobs.first?.state == .failed)
        #expect(queue.jobs.first?.media == item)
    }

    @Test func rejectsIncompleteOrChangedContentAndAllowsRetry() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.catalog.library.root) }
        var download = VMCodexDownload(catalog: fixture.catalog)
        download.transfer = { _, destination, _, _ in try Data([1]).write(to: destination) }
        await #expect(throws: AgentVMError.self) { try await download.fetch(fixture.offer) { _ in } }
        #expect(try fixture.catalog.catalog().isEmpty)
        download.transfer = { _, destination, _, _ in
            try Data(repeating: 0, count: Int(fixture.offer.bytes)).write(to: destination)
        }
        await #expect(throws: AgentVMError.self) { try await download.fetch(fixture.offer) { _ in } }
        #expect(try fixture.catalog.catalog().isEmpty)
        download.transfer = { _, destination, _, _ in
            try FileManager.default.copyItem(at: fixture.file, to: destination)
        }
        let item = try await download.fetch(fixture.offer) { _ in }
        #expect(fixture.catalog.managedOffer(for: item) == fixture.offer)
        #expect(try fixture.catalog.catalog() == [item])
        let receipt = fixture.catalog.receiptFile(item.id)
        try Data("invalid".utf8).write(to: receipt)
        #expect(fixture.catalog.managedOffer(for: item) == nil)
        let local = try await download.fetch(fixture.offer) { _ in }
        #expect(local == item)
        #expect(fixture.catalog.managedOffer(for: item) == nil)
    }

    @Test func canceledWaiterLeavesTheOtherRequestRunning() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.catalog.library.root) }
        let transfer = TransferState()
        let download = VMCodexDownload(catalog: fixture.catalog) { _, destination, _, _ in
            transfer.transfers += 1
            while !transfer.proceed { try await Task.sleep(for: .milliseconds(20)) }
            try FileManager.default.copyItem(at: fixture.file, to: destination)
        }
        let first = Task { try await download.fetch(fixture.offer) { _ in } }
        defer { first.cancel() }
        let state = fixture.catalog.managedState.appending(path: fixture.offer.id)
        let deadline = ContinuousClock.now + .seconds(5)
        while transfer.transfers == 0, .now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(transfer.transfers == 1)
        let second = Task { try await download.fetch(fixture.offer) { _ in } }
        defer { second.cancel() }
        while .now < deadline {
            let leases = try FileManager.default.contentsOfDirectory(at: state, includingPropertiesForKeys: nil)
            if leases.filter({ $0.lastPathComponent.hasPrefix("request-") }).count == 2 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(.now < deadline)
        first.cancel()
        try await Task.sleep(for: .milliseconds(250))
        transfer.proceed = true
        await #expect(throws: CancellationError.self) { try await first.value }
        let item = try await second.value
        #expect(item.version == fixture.offer.version)
        #expect(transfer.transfers == 1)
        #expect(try fixture.catalog.catalog() == [item])
    }

    @Test func offlineGuestRequestsOnlyKnownReleasesAndReusesOneVerifiedDownload() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.catalog.library.root) }
        let transfer = TransferState()
        let download = VMCodexDownload(catalog: fixture.catalog) { source, destination, bytes, _ in
            #expect(source == VMCodexReleases.url(fixture.offer) && bytes == fixture.offer.bytes)
            transfer.transfers += 1
            try FileManager.default.copyItem(at: fixture.file, to: destination)
        }
        for _ in 0..<2 {
            let vm = UUID()
            let library = fixture.catalog.library
            let store = VMInstallationQueueStore(library: library, vm: vm)
            try FileManager.default.createDirectory(at: library.instance(vm), withIntermediateDirectories: false)
            let path = library.instance(vm).appending(path: "boot")
            let storage = VMInstallerStorage(catalog: fixture.catalog, session: path)
            try storage.prepare()
            let session = GuestShutdown.Session(guestBoot: UUID(), user: 501, app: UUID())
            let service = VMInstallerService(
                storage: storage, current: { session }, queue: store, boot: UUID(),
                releases: { version in
                    guard version == fixture.offer.version else { throw AgentVMError("Metadata unavailable") }
                    return [fixture.offer]
                }, download: download, report: { _ in })
            func send(_ operation: GuestInstallerWire.Operation) async -> GuestInstallerWire.Reply {
                await service.handle(.init(session: session, operation: operation))
            }
            let revision = try store.read().revision
            let raw = GuestInstallationQueue.Edit.downloadCodex(fixture.offer, latest: false)
            let request = GuestInstallerWire.Operation.downloadCodex(
                id: fixture.offer.id, latest: false, after: nil, revision: revision)
            guard case .failed = await send(.edit(raw, revision: revision)),
                case .failed = await send(request),
                case .codexReleases(let known) = await send(.codexReleases(version: fixture.offer.version))
            else {
                Issue.record("An unlisted request was allowed or a known release was rejected.")
                return
            }
            #expect(known == [fixture.offer])
            guard case .queue(let queued) = await send(request) else {
                Issue.record("Could not queue the requested release.")
                return
            }
            #expect(queued.jobs.first?.offer == fixture.offer)
            _ = await send(.poll)
            let deadline = ContinuousClock.now + .seconds(10)
            while service.busy, .now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            guard case .install(let attempt, let item) = await send(.poll),
                case .ready(let media) = await send(.prepare(request: attempt, item: item.id, fromManager: true))
            else {
                Issue.record("The selected installer was not staged.")
                return
            }
            #expect(media.digest == fixture.offer.digest && media.item.version == fixture.offer.version)
            _ = await send(.release(request: attempt))
            _ = await send(.finish(request: attempt, version: item.version))
            #expect(try store.read().jobs.first?.state == .verified)
            guard case .failed = await send(.codexReleases(version: nil)),
                case .catalog(let local) = await send(.catalog)
            else {
                Issue.record("Local installers should remain available after metadata failure.")
                return
            }
            #expect(local == [item])
            await service.stop()
        }
        #expect(transfer.transfers == 1)
    }

    @Test func lastConsumerCancelsTransferAndFreshRequestCanRecover() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.catalog.library.root) }
        let state = TransferState()
        let download = VMCodexDownload(catalog: fixture.catalog) { _, destination, _, _ in
            state.transfers += 1
            try Data([1]).write(to: destination)
            while !state.proceed { try await Task.sleep(for: .milliseconds(20)) }
            try FileManager.default.removeItem(at: destination)
            try FileManager.default.copyItem(at: fixture.file, to: destination)
        }
        let first = Task { try await download.fetch(fixture.offer) { _ in } }
        defer { first.cancel() }
        let deadline = ContinuousClock.now + .seconds(5)
        while state.transfers == 0, .now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(state.transfers == 1)
        first.cancel()
        await #expect(throws: CancellationError.self) { try await first.value }
        #expect(try fixture.catalog.catalog().isEmpty)
        state.proceed = true
        let result = try await download.fetch(fixture.offer) { _ in }
        #expect(state.transfers == 2)
        #expect(try fixture.catalog.catalog() == [result])
    }

    @Test func changedGuestCannotUseAnOldOfferOrInheritAnInFlightDownload() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.catalog.library.root) }
        let state = TransferState()
        let library = fixture.catalog.library
        let store = VMInstallationQueueStore(library: library, vm: UUID())
        try FileManager.default.createDirectory(at: library.instance(store.vm), withIntermediateDirectories: false)
        let path = library.instance(store.vm).appending(path: "boot")
        let storage = VMInstallerStorage(catalog: fixture.catalog, session: path)
        try storage.prepare()
        let download = VMCodexDownload(catalog: fixture.catalog) { _, destination, _, _ in
            state.transfers += 1
            while !state.proceed { try await Task.sleep(for: .milliseconds(20)) }
            try FileManager.default.copyItem(at: fixture.file, to: destination)
        }
        let service = VMInstallerService(
            storage: storage, current: { state.session }, queue: store, boot: UUID(),
            releases: { _ in [fixture.offer] }, download: download, report: { _ in })
        func send(_ operation: GuestInstallerWire.Operation) async -> GuestInstallerWire.Reply {
            await service.handle(.init(session: state.session, operation: operation))
        }
        let request = GuestInstallerWire.Operation.downloadCodex(
            id: fixture.offer.id, latest: false, after: nil, revision: try store.read().revision)
        _ = await send(.codexReleases(version: nil))
        state.session = .init(guestBoot: state.session.guestBoot, user: 501, app: UUID())
        guard case .failed = await send(request) else {
            Issue.record("A new session inherited an old offer.")
            return
        }
        _ = await send(.codexReleases(version: nil))
        _ = await send(request)
        _ = await send(.poll)
        let deadline = ContinuousClock.now + .seconds(5)
        while state.transfers == 0, .now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(state.transfers == 1)
        state.session = .init(guestBoot: state.session.guestBoot, user: 501, app: UUID())
        state.proceed = true
        while service.busy, .now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let failed = try store.read()
        #expect(failed.jobs.first?.state == .failed)
        #expect(try fixture.catalog.catalog().count == 1)
        guard case .accepted = await send(.poll) else {
            Issue.record("The replacement Guest received an unapproved installation.")
            return
        }
        let job = try #require(failed.jobs.first)
        _ = await send(.edit(.retry(job.id), revision: failed.revision))
        _ = await send(.poll)
        while service.busy, .now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        guard case .install(_, let item) = await send(.poll) else {
            Issue.record("The explicit retry did not reuse the verified package.")
            return
        }
        #expect(item.version == fixture.offer.version && state.transfers == 1)
        await service.stop()
    }

    private func makeFixture() throws -> (catalog: VMInstallerLibrary, file: URL, offer: GuestCodexOffer) {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let library = VMLibrary(root: root)
        try library.prepare()
        let file = root.appending(path: GuestCodexReleaseArchive.filename)
        let members = ["bin/codex", "bin/codex-code-mode-host", "codex-path/rg", "codex-package.json"]
        for name in members {
            let target = root.appending(path: name)
            try FileManager.default.createDirectory(
                at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            let json = #"{"version":"1.2.3","target":"aarch64-apple-darwin","variant":"codex"}"#
            try Data(json.utf8).write(to: target)
        }
        let tar = Process()
        tar.executableURL = URL(filePath: "/usr/bin/tar")
        tar.currentDirectoryURL = root
        tar.arguments = ["-czf", file.path] + members
        try tar.run()
        tar.waitUntilExit()
        try #require(tar.terminationStatus == 0)
        let (handle, bytes) = try GuestDeveloperToolsJob.openFile(file)
        defer { try? handle.close() }
        let digest = try GuestDeveloperToolsJob.digest(of: handle, bytes: bytes)
        let offer = GuestCodexOffer(version: "1.2.3", bytes: bytes, digest: digest)
        return (VMInstallerLibrary(library: library), file, offer)
    }
}
