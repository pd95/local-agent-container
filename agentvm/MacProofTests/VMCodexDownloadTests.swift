import Foundation
import Testing

@testable import AgentVM

@MainActor
struct VMCodexDownloadTests {
    @MainActor private final class TransferState {
        var transfers = 0
        var proceed = false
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
