import Foundation
import Testing

@testable import AgentVM

@MainActor
struct VMRestoreImageCacheTests {
    @Test func listsCompatibleCacheEntriesWithoutFetchingAndSkipsInvalidFiles() async throws {
        try await withLibrary { library in
            let cache = VMRestoreImageCache(library: library, inspect: inspect) { _, _, _ in
                Issue.record("Listing cached restore images must not start a download.")
            }
            #expect(try await cache.availableImages().isEmpty)
            #expect(!FileManager.default.fileExists(atPath: library.root.path))
            try FileManager.default.createDirectory(at: cache.directory, withIntermediateDirectories: true)
            let valid = cache.directory.appending(path: "macOS-26C62.ipsw")
            try Data("26C62".utf8).write(to: valid)
            for name in ["macOS-26C63.ipsw", "user-copy.ipsw", "macOS-.ipsw", "macOS-26.C62.ipsw"] {
                try Data("26C62".utf8).write(to: cache.directory.appending(path: name))
            }
            try FileManager.default.createSymbolicLink(
                at: cache.directory.appending(path: "macOS-26C64.ipsw"), withDestinationURL: valid)
            let writable = cache.directory.appending(path: "macOS-26C65.ipsw")
            try Data("26C65".utf8).write(to: writable)
            try FileManager.default.setAttributes([.posixPermissions: 0o660], ofItemAtPath: writable.path)
            let entries = try await cache.availableImages()
            #expect(entries.map(\.url) == [valid])
            #expect(entries.map(\.info.build) == ["26C62"])
            let sizes = try valid.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey])
            #expect(entries.first?.allocatedBytes == (sizes.totalFileAllocatedSize ?? sizes.fileAllocatedSize))
        }
    }

    @Test func prefetchCannotRecreateAnUnavailableLibrary() async throws {
        try await withLibrary { library in
            let unavailable = VMLibrary(root: library.root, mustExist: true)
            let cache = VMRestoreImageCache(library: unavailable, inspect: inspect) { _, _, _ in
                Issue.record("A missing library must not start a download.")
            }
            await #expect(throws: AgentVMError.self) { try await cache.availableImages() }
            await #expect(throws: AgentVMError.self) { try await cache.acquire(offer()) { _ in } }
            #expect(!FileManager.default.fileExists(atPath: library.root.path))
        }
    }

    @Test func cacheOnlyLibraryCanBeSelectedAfterPrefetch() async throws {
        try await withLibrary { library in
            let suite = "local.agentctl.AgentVM.cache-choice-test-\(UUID().uuidString)"
            let preferences = try #require(UserDefaults(suiteName: suite))
            defer { preferences.removePersistentDomain(forName: suite) }
            let cache = VMRestoreImageCache(library: library, inspect: inspect) { _, destination, _ in
                try Data("26C62".utf8).write(to: destination)
            }
            let downloaded = try await cache.acquire(offer()) { _ in }
            #expect(try FileManager.default.contentsOfDirectory(atPath: library.root.path) == ["installers"])
            let selected = try VMLibrary.choose(library.root, preferences: preferences)
            #expect(try selected.records().isEmpty)
            let selectedCache = VMRestoreImageCache(library: selected, inspect: inspect)
            #expect(try await selectedCache.availableImages().map(\.url) == [downloaded])

            let unrelated = library.root.appending(path: "unrelated")
            let genericInstallers = unrelated.appending(path: "installers")
            try FileManager.default.createDirectory(at: genericInstallers, withIntermediateDirectories: true)
            try Data("notes".utf8).write(to: genericInstallers.appending(path: "notes.txt"))
            #expect(throws: AgentVMError.self) { try VMLibrary.choose(unrelated, preferences: preferences) }
        }
    }

    @Test func readOnlyLookupAndReuseOfVerifiedBuild() async throws {
        try await withLibrary { library in
            var transfers = 0
            let cache = VMRestoreImageCache(library: library, inspect: inspect) { _, destination, _ in
                transfers += 1
                try Data("26C62".utf8).write(to: destination)
            }
            let image = offer()
            #expect(try await cache.cachedImage(for: image) == nil)
            #expect(!FileManager.default.fileExists(atPath: library.root.path))

            let downloaded = try await cache.acquire(image) { _ in }
            #expect(try await cache.cachedImage(for: image) == downloaded)
            #expect(try await cache.acquire(image) { _ in } == downloaded)
            #expect(downloaded.lastPathComponent == "macOS-26C62.ipsw")
            #expect(transfers == 1)
            #expect(try library.records().isEmpty && library.attempts().isEmpty)
            try expectNoStaging(in: cache.directory)
        }
    }

    @Test func mismatchedBuildPreservesOlderCacheContents() async throws {
        try await withLibrary { library in
            let cache = VMRestoreImageCache(library: library, inspect: inspect) { _, destination, _ in
                try Data("26C63".utf8).write(to: destination)
            }
            try FileManager.default.createDirectory(at: cache.directory, withIntermediateDirectories: true)
            let previous = cache.directory.appending(path: "macOS-26C62.ipsw")
            try Data("26C61".utf8).write(to: previous)

            await #expect(throws: AgentVMError.self) { try await cache.acquire(offer()) { _ in } }
            #expect(try String(contentsOf: previous, encoding: .utf8) == "26C61")
            #expect(try await cache.cachedImage(for: offer()) == nil)
            try expectNoStaging(in: cache.directory)
        }
    }

    @Test func cancellationRemovesStagingWithoutPublishing() async throws {
        try await withLibrary { library in
            let cache = VMRestoreImageCache(library: library, inspect: inspect) { _, destination, _ in
                try Data("26C62".utf8).write(to: destination)
                throw CancellationError()
            }
            await #expect(throws: CancellationError.self) { try await cache.acquire(offer()) { _ in } }
            #expect(try await cache.cachedImage(for: offer()) == nil)
            try expectNoStaging(in: cache.directory)
        }
    }

    @Test func selectedReleaseReusesCacheOnlyAfterVerifyingItsVersionAndBuild() async throws {
        let offer = try #require(VMRestoreImageOffer.selectedReleases.first { $0.version.majorVersion == 14 })
        try await withLibrary { library in
            let wrongVersion = OperatingSystemVersion(majorVersion: 14, minorVersion: 7, patchVersion: 1)
            var usesWrongVersion = true
            var requests: [URL] = []
            let cache = VMRestoreImageCache(library: library) { location in
                let build = try String(contentsOf: location, encoding: .utf8)
                let version = usesWrongVersion ? wrongVersion : offer.version
                return VMRestoreImageInfo(version: version, build: build, resourceBounds: try fixtureBounds())
            } download: { requested, destination, _ in
                requests.append(requested.url)
                try Data(offer.build.utf8).write(to: destination)
            }
            await #expect(throws: AgentVMError.self) { try await cache.acquire(offer) { _ in } }
            #expect(try await cache.availableImages().isEmpty)

            usesWrongVersion = false
            let downloaded = try await cache.acquire(offer) { _ in }
            #expect(downloaded.lastPathComponent == "macOS-\(offer.build).ipsw")
            #expect(try await cache.acquire(offer) { _ in } == downloaded)
            #expect(requests == [offer.url, offer.url])
            try expectNoStaging(in: cache.directory)
        }
    }

    @Test func selectedReleasesUseDistinctAppleCDNFiles() {
        let releases = VMRestoreImageOffer.selectedReleases
        #expect(releases.map(\.version.majorVersion) == [27, 26, 15, 14, 13, 12])
        #expect(Set(releases.map(\.build)).count == releases.count)
        for offer in releases {
            #expect(offer.hasValidDownloadURL)
            #expect(offer.url.host == "updates.cdn-apple.com")
            #expect(offer.url.pathComponents.count >= 4)
            #expect((offer.downloadSize ?? 0) > 0)
            let otherHost = URL(string: "https://www.apple.com/robots.txt")
            let allowsOtherHost = VMRestoreImageDownload.permitsDownload(
                from: otherHost, requiredHost: offer.requiredDownloadHost)
            #expect(allowsOtherHost == false)
        }
    }

    @Test func catalogMergesExactReleasesAndPreservesCacheOnlyImages() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "avm-catalog-\(UUID().uuidString)")
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let identity = try VMFileIdentity(of: file)
        let newest = offer()
        let otherVersion = OperatingSystemVersion(majorVersion: 27, minorVersion: 2, patchVersion: 1)
        let cacheOnly = VMRestoreImageCache.Entry(
            url: URL(filePath: "/tmp/cache-only.ipsw"),
            info: VMRestoreImageInfo(version: otherVersion, build: newest.build, resourceBounds: try fixtureBounds()),
            allocatedBytes: nil, identity: identity)
        let cachedNewest = VMRestoreImageCache.Entry(
            url: URL(filePath: "/tmp/cached.ipsw"),
            info: VMRestoreImageInfo(version: newest.version, build: newest.build, resourceBounds: try fixtureBounds()),
            allocatedBytes: 4096, identity: identity)
        let rows = VMRestoreImageCatalog.rows(cached: [cacheOnly, cachedNewest], latest: newest)
        #expect(rows.count == VMRestoreImageOffer.selectedReleases.count + 1)
        #expect(rows.first?.isLatest == true)
        #expect(rows.first?.offer?.requiredDownloadHost == "updates.cdn-apple.com")
        #expect(rows.first?.local?.allocatedBytes == 4096)
        let second = try #require(rows.dropFirst().first)
        #expect(second.local?.url == cacheOnly.url)
        #expect(second.local?.allocatedBytes == nil)
        #expect(second.offer == nil)
        let reordered = VMRestoreImageCatalog.rows(cached: [cachedNewest, cacheOnly], latest: newest)
        #expect(rows.map(\.id) == reordered.map(\.id))
    }

    @Test func cacheRejectsSymbolicLinksAndConcurrentWriters() async throws {
        try await withLibrary { library in
            let cache = VMRestoreImageCache(library: library, inspect: inspect) { _, _, _ in
                Issue.record("An unavailable cache entry must not start a transfer.")
            }
            try FileManager.default.createDirectory(at: cache.directory, withIntermediateDirectories: true)
            let localImage = library.root.appending(path: "local-choice.ipsw")
            try Data("26C62".utf8).write(to: localImage)
            let link = cache.directory.appending(path: "macOS-26C62.ipsw")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: localImage)
            await #expect(throws: AgentVMError.self) { try await cache.acquire(offer()) { _ in } }
            #expect(try String(contentsOf: link, encoding: .utf8) == "26C62")

            try FileManager.default.removeItem(at: link)
            try Data("26C62".utf8).write(to: link)
            try FileManager.default.setAttributes([.posixPermissions: 0o660], ofItemAtPath: link.path)
            await #expect(throws: AgentVMError.self) { try await cache.acquire(offer()) { _ in } }
            #expect(try String(contentsOf: link, encoding: .utf8) == "26C62")
            try FileManager.default.removeItem(at: link)
            let lock = try VMFileLock(at: cache.directory.appending(path: ".26C62.lock"))
            defer { lock.release() }
            await #expect(throws: AgentVMError.self) { try await cache.acquire(offer()) { _ in } }
            try expectNoStaging(in: cache.directory)
        }
    }

    @Test func trashMovesOnlyTheConfirmedFileAndRejectsAnActiveReaderThroughAnAlias() async throws {
        try await withLibrary { library in
            let files = FileManager.default
            let cache = VMRestoreImageCache(library: library, inspect: inspect) { _, destination, _ in
                try Data("26C62".utf8).write(to: destination)
            }
            let url = try await cache.acquire(offer()) { _ in }
            let entries = try await cache.availableImages()
            let entry = try #require(entries.first)
            try files.setAttributes([.posixPermissions: 0o400], ofItemAtPath: url.path)

            let hardLink = library.root.appending(path: "linked.ipsw")
            try files.linkItem(at: url, to: hardLink)
            let symlink = library.root.appending(path: "alias.ipsw")
            try files.createSymbolicLink(at: symlink, withDestinationURL: hardLink)
            let reader = try VMRestoreImageFileLease(symlink, access: .read)
            defer { reader.release() }
            let secondReader = try VMRestoreImageFileLease(url, access: .read)
            defer { secondReader.release() }
            #expect(reader.holds(entry.identity))
            #expect(throws: AgentVMError.self) {
                try cache.moveToTrash(entry) { _ in Issue.record("A restore reader still holds this image.") }
            }
            #expect(files.fileExists(atPath: url.path))

            reader.release()
            #expect(throws: AgentVMError.self) {
                try cache.moveToTrash(entry) { _ in Issue.record("The second restore reader still holds this image.") }
            }
            secondReader.release()
            var trashed: NSURL?
            defer { if let trashed { try? files.removeItem(at: trashed as URL) } }
            try cache.moveToTrash(entry) { try files.trashItem(at: $0, resultingItemURL: &trashed) }
            let trashURL = try #require(trashed as URL?)
            #expect(files.fileExists(atPath: trashURL.path))
            #expect(try VMFileIdentity(of: trashURL) == entry.identity)
            #expect(files.fileExists(atPath: url.path) == false)
            #expect(files.fileExists(atPath: hardLink.path))
            #expect(try await cache.availableImages().isEmpty)
        }
    }

    @Test func trashRejectsExternalAndReplacedImages() async throws {
        try await withLibrary { library in
            let cache = VMRestoreImageCache(library: library, inspect: inspect) { _, destination, _ in
                try Data("26C62".utf8).write(to: destination)
            }
            let url = try await cache.acquire(offer()) { _ in }
            let entries = try await cache.availableImages()
            let entry = try #require(entries.first)
            let externalURL = library.root.appending(path: url.lastPathComponent)
            try FileManager.default.copyItem(at: url, to: externalURL)
            let external = VMRestoreImageCache.Entry(
                url: externalURL, info: entry.info, allocatedBytes: nil, identity: try VMFileIdentity(of: externalURL))
            #expect(cache.manages(externalURL) == false)
            #expect(throws: AgentVMError.self) {
                try cache.moveToTrash(external) { _ in Issue.record("An external file reached Trash.") }
            }

            try Data("26C62".utf8).write(to: url, options: .atomic)
            #expect(throws: AgentVMError.self) {
                try cache.moveToTrash(entry) { _ in Issue.record("A replacement file reached Trash.") }
            }
        }
    }

    @Test func cacheCannotReplaceAnImageWhileItHasARestoreReader() async throws {
        try await withLibrary { library in
            let offer = offer()
            let wrong = OperatingSystemVersion(majorVersion: 27, minorVersion: 2, patchVersion: 1)
            let cache = VMRestoreImageCache(library: library) { location in
                let text = try String(contentsOf: location, encoding: .utf8)
                let version = text == "old" ? wrong : offer.version
                return VMRestoreImageInfo(version: version, build: offer.build, resourceBounds: try fixtureBounds())
            } download: { _, destination, _ in
                try Data("new".utf8).write(to: destination)
            }
            try FileManager.default.createDirectory(at: cache.directory, withIntermediateDirectories: true)
            let url = cache.directory.appending(path: "macOS-\(offer.build).ipsw")
            try Data("old".utf8).write(to: url)
            let reader = try VMRestoreImageFileLease(url, access: .read)
            defer { reader.release() }
            await #expect(throws: AgentVMError.self) { try await cache.acquire(offer) { _ in } }
            #expect(try String(contentsOf: url, encoding: .utf8) == "old")
            try expectNoStaging(in: cache.directory)

            reader.release()
            #expect(try await cache.acquire(offer) { _ in } == url)
            #expect(try String(contentsOf: url, encoding: .utf8) == "new")
        }
    }

    @Test(.enabled(if: VMRestoreImageCacheTests.liveLookupEnabled, "Use AgentVM Prepare Proof."))
    func findsLatestCompatibleImageAndDownloadsSmallAppleFile() async throws {
        let latest = try await VMRestoreImageOffer.lookup()
        #expect(latest.hasValidDownloadURL)
        #expect(latest.build.isEmpty == false)
        print("Apple offers \(latest.title) for this Mac.")

        try await withLibrary { library in
            try FileManager.default.createDirectory(at: library.root, withIntermediateDirectories: false)
            let target = library.root.appending(path: "apple-robots.txt")
            let source = try #require(URL(string: "https://www.apple.com/robots.txt"))
            try await VMRestoreImageDownload.fetch(from: source, to: target) { _ in }
            let downloaded = try VMFileIdentity(of: target)
            #expect(downloaded.size > 0)
        }
    }

    nonisolated private static var liveLookupEnabled: Bool {
        ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "prepare"
    }

    private func fixtureBounds() throws -> VMResourceBounds {
        try VMResourceBounds(
            minimum: VMResourceMinimum(cpuCount: 2, memoryBytes: 4 << 30),
            maximum: VMResourceMinimum(cpuCount: 8, memoryBytes: 32 << 30))
    }

    private func offer() -> VMRestoreImageOffer {
        VMRestoreImageOffer(
            version: OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0), build: "26C62",
            url: URL(string: "https://updates.cdn-apple.com/example.ipsw")!, source: .latestSupported)
    }

    private func inspect(_ url: URL) throws -> VMRestoreImageInfo {
        let build = try String(contentsOf: url, encoding: .utf8)
        return VMRestoreImageInfo(version: offer().version, build: build, resourceBounds: try fixtureBounds())
    }

    private func expectNoStaging(in directory: URL) throws {
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(!names.contains(where: { $0.hasPrefix(".incoming-") }))
    }

    private func withLibrary(_ test: (VMLibrary) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "avm-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try await test(VMLibrary(root: root))
    }
}
