import AppKit
import Foundation
import SwiftUI
import Testing

@testable import AgentVM

@MainActor
struct VMCodexDownloadTests {
    @MainActor private final class TransferState {
        var transfers = 0
        var proceed = false
        var session = GuestShutdown.Session(guestBoot: UUID(), user: 501, app: UUID())
    }

    @Test func acceptsOnlyStableExactPublicPackages() async throws {
        let offer = GuestCodexOffer(version: "1.2.3", bytes: 120, digest: String(repeating: "a", count: 64))
        let asset: [String: Any] = [
            "name": GuestCodexReleaseArchive.filename, "size": offer.bytes, "digest": "sha256:" + offer.digest,
            "browser_download_url": VMCodexReleases.url(offer).absoluteString,
        ]
        let release: [String: Any] = [
            "tag_name": "rust-v1.2.3", "draft": false, "prerelease": false, "assets": [asset],
        ]
        let data = try JSONSerialization.data(withJSONObject: release)
        let exact = try await VMCodexReleases.search(exact: "1.2.3") { path in
            #expect(path == "/tags/rust-v1.2.3")
            return data
        }
        #expect(exact == [offer])
        #expect(GuestCodexChoices.selection(for: nil, offers: [offer], allowsLatest: true) == "latest")
        #expect(GuestCodexChoices.selection(for: offer.version, offers: [offer], allowsLatest: true) == offer.id)
        #expect(GuestCodexChoices.selection(for: "1.2.4", offers: [offer], allowsLatest: true) == nil)
        await #expect(throws: AgentVMError.self) { try await VMCodexReleases.search(exact: "1.2.4") { _ in data } }
        let variants: [[String: Any]] = [
            ["draft": true], ["prerelease": true], ["tag_name": "rust-v1.2.3-beta"],
            ["assets": [asset, asset]], ["assets": [asset.merging(["digest": "sha256:bad"]) { _, new in new }]],
            ["assets": [asset.merging(["browser_download_url": "https://example.invalid/file"]) { _, new in new }]],
        ]
        for change in variants {
            let invalid = try JSONSerialization.data(withJSONObject: release.merging(change) { _, new in new })
            await #expect(throws: AgentVMError.self) {
                try await VMCodexReleases.search(exact: "1.2.3") { _ in invalid }
            }
        }
    }

    @Test func skipsPrereleasePagesAndSortsOnlyCompatibleOffers() async throws {
        let older = GuestCodexOffer(version: "1.2.9", bytes: 120, digest: String(repeating: "a", count: 64))
        let newer = GuestCodexOffer(version: "1.2.10", bytes: 125, digest: String(repeating: "b", count: 64))
        func release(_ offer: GuestCodexOffer, prerelease: Bool = false) -> [String: Any] {
            let asset: [String: Any] = [
                "name": GuestCodexReleaseArchive.filename, "size": offer.bytes, "digest": "sha256:" + offer.digest,
                "browser_download_url": VMCodexReleases.url(offer).absoluteString,
            ]
            return ["tag_name": "rust-v" + offer.version, "draft": false, "prerelease": prerelease, "assets": [asset]]
        }
        let preview = release(newer, prerelease: true)
        let first = try JSONSerialization.data(withJSONObject: Array(repeating: preview, count: 10))
        let mixed = try JSONSerialization.data(withJSONObject: [preview, release(older), release(newer)])
        var paths: [String] = []
        let offers = try await VMCodexReleases.search { path in
            paths.append(path)
            return paths.count == 1 ? first : mixed
        }
        #expect(paths == ["?per_page=10&page=1", "?per_page=10&page=2"])
        #expect(offers == [newer, older])
    }

    @Test func distinguishesExhaustionFromAnIncompleteSearch() async throws {
        let preview: [String: Any] = [
            "tag_name": "rust-v1.2.3-alpha", "draft": false, "prerelease": true, "assets": [],
        ]
        let page = try JSONSerialization.data(withJSONObject: Array(repeating: preview, count: 10))
        var requests = 0
        do {
            _ = try await VMCodexReleases.search { _ in
                requests += 1
                return page
            }
            Issue.record("Expected a bounded search.")
        } catch let error as AgentVMError {
            #expect(error.message.contains("releases checked"))
            #expect(requests == 6)
        }
        do {
            _ = try await VMCodexReleases.search { _ in Data("[]".utf8) }
            Issue.record("Expected an exhausted release list.")
        } catch let error as AgentVMError {
            #expect(error.message.contains("No matching Codex package"))
        }
        requests = 0
        await #expect(throws: URLError.self) {
            try await VMCodexReleases.search { _ in
                requests += 1
                if requests == 2 { throw URLError(.notConnectedToInternet) }
                return page
            }
        }
        #expect(requests == 2)
        await #expect(throws: DecodingError.self) {
            try await VMCodexReleases.search { _ in Data("{}".utf8) }
        }
        await #expect(throws: CancellationError.self) {
            try await VMCodexReleases.search { _ in throw CancellationError() }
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

    @Test func protectsStoppedQueuesPinsAndStagingAgainstStalePreviews() throws {
        let first = try makeFixture()
        let second = try makeFixture(version: "1.3.0")
        defer {
            try? FileManager.default.removeItem(at: first.catalog.library.root)
            try? FileManager.default.removeItem(at: second.catalog.library.root)
        }
        let catalog = first.catalog
        let old = try catalog.importDownload(first.file, offer: first.offer)
        let newest = try catalog.importDownload(second.file, offer: second.offer)
        let vm = VMRecord(
            id: UUID(), name: "Stopped Proof", release: "27.3", build: "proof", diskGiB: 4, cpuCount: 4, memoryGiB: 8)
        let location = catalog.library.instance(vm.id)
        try FileManager.default.createDirectory(at: location, withIntermediateDirectories: false)
        try catalog.library.write(vm, to: location.appending(path: "vm.json"))
        let queue = VMInstallationQueueStore(library: catalog.library, vm: vm.id)
        let preview = try catalog.storage()
        let group = try #require(preview.products.first)
        #expect(preview.policy.keep.isEmpty && group.candidates(keeping: 1).map(\.item) == [old])
        #expect(preview.bytes == old.bytes + newest.bytes)
        func cleanup() throws {
            try catalog.applyRetention(preview: preview, product: group.id, keeping: 1, automatic: true)
        }
        try catalog.setPin(old.id, pinned: true)
        #expect(throws: AgentVMError.self) { try cleanup() }
        try catalog.setPin(old.id, pinned: false)
        let lease = try catalog.lease(old.id)
        #expect(throws: AgentVMError.self) { try cleanup() }
        lease.release()
        try queue.update {
            try $0.edit(.add(old), revision: $0.revision)
            try $0.edit(.pause(true), revision: $0.revision)
        }
        #expect(throws: AgentVMError.self) { try cleanup() }
        let protected = try catalog.storage()
        #expect(protected.products.first?.candidates(keeping: 1).isEmpty == true)
        #expect(try catalog.catalog().contains(old))
        let job = try #require(try queue.read().jobs.first)
        try queue.update { try $0.edit(.cancel(job.id), revision: $0.revision) }
        let path = location.appending(path: "installation-queue.json")
        let saved = try Data(contentsOf: path)
        try Data([0]).write(to: path)
        #expect(throws: (any Error).self) { try cleanup() }
        #expect(try catalog.catalog().contains(old))
        try saved.write(to: path)
        try cleanup()
        #expect(try catalog.catalog() == [newest])
        #expect(try catalog.storage().policy.keep[group.id] == 1)
        #expect(throws: AgentVMError.self) {
            try queue.update { try $0.edit(.add(old), revision: $0.revision) }
        }
        #expect(throws: AgentVMError.self) { try catalog.lease(old.id) }
        #expect(try queue.read().waiting.isEmpty)
    }

    @Test func automaticRetentionKeepsManualUnknownPinnedAndNewImports() throws {
        let first = try makeFixture()
        let next = try makeFixture(version: "1.3.0")
        let third = try makeFixture(version: "1.4.0")
        let newest = try makeFixture(version: "1.5.0")
        let sources = [first, next, third, newest]
        defer {
            for source in sources { try? FileManager.default.removeItem(at: source.catalog.library.root) }
        }
        let catalog = first.catalog
        let manual = try catalog.importInstaller(first.file)
        let pinned = try catalog.importDownload(next.file, offer: next.offer)
        try catalog.setPin(pinned.id, pinned: true)
        let preview = try catalog.storage()
        let group = try #require(preview.products.first)
        try catalog.applyRetention(preview: preview, product: group.id, keeping: 1, automatic: true)
        let removed = try catalog.importDownload(third.file, offer: third.offer)
        let latest = try catalog.importDownload(newest.file, offer: newest.offer)
        #expect(try catalog.catalog() == [latest, pinned, manual])
        #expect(try !catalog.catalog().contains(removed))
        #expect(try catalog.storage().products.first?.versions.last?.origin == "Imported")
        try catalog.setPin(pinned.id, pinned: false)
        try Data([0]).write(to: catalog.receiptFile(pinned.id))
        let unknown = try catalog.storage()
        #expect(unknown.products.first?.candidates(keeping: 1).isEmpty == true)
        #expect(unknown.products.first?.versions[1].origin == "Origin unknown")
        try catalog.keepAll(group.id)
        #expect(try catalog.storage().policy.keep.isEmpty)
    }

    @Test func ranksCombinedProductsAndPresentsStoragePreview() async throws {
        let first = try makeFixture()
        let second = try makeFixture(version: "1.3.0")
        defer {
            try? FileManager.default.removeItem(at: first.catalog.library.root)
            try? FileManager.default.removeItem(at: second.catalog.library.root)
        }
        let catalog = first.catalog
        let one = try catalog.importDownload(first.file, offer: first.offer)
        let two = try catalog.importDownload(second.file, offer: second.offer)
        let custom = catalog.library.root.appending(path: "Example.pkg")
        let bytes = max(one.bytes, two.bytes) + 1
        try Data(repeating: 1, count: Int(bytes)).write(to: custom)
        let manual = try catalog.importInstaller(custom)
        let storage = try catalog.storage()
        #expect(storage.bytes == one.bytes + two.bytes + manual.bytes)
        #expect(storage.products.map(\.id) == ["Codex CLI", "Example"])
        let product = try #require(storage.products.first)
        #expect(product.versions.map(\.item) == [two, one])
        #expect(product.versions.map(\.origin) == ["Downloaded", "Downloaded"])
        #expect(storage.policy.keep.isEmpty)
        #expect(product.candidates(keeping: 1).map(\.item) == [one])
        let content = NSHostingController(rootView: VMInstallerStorageSheet(catalog: catalog))
        let window = NSWindow(contentViewController: content)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.setContentSize(.init(width: 650, height: 500))
        window.orderBack(nil)
        try await Task.sleep(for: .milliseconds(250))
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(content.view.window === window)
        #expect(try catalog.catalog().count == 3)
    }

    private func makeFixture(
        version: String = "1.2.3"
    ) throws -> (catalog: VMInstallerLibrary, file: URL, offer: GuestCodexOffer) {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let library = VMLibrary(root: root)
        try library.prepare()
        let file = root.appending(path: GuestCodexReleaseArchive.filename)
        let members = ["bin/codex", "bin/codex-code-mode-host", "codex-path/rg", "codex-package.json"]
        for name in members {
            let target = root.appending(path: name)
            try FileManager.default.createDirectory(
                at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            let json = #"{"version":"\#(version)","target":"aarch64-apple-darwin","variant":"codex"}"#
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
        let offer = GuestCodexOffer(version: version, bytes: bytes, digest: digest)
        return (VMInstallerLibrary(library: library), file, offer)
    }
}
