import Foundation
import Testing

@testable import AgentVM

@MainActor
struct VMRestoreImageCacheTests {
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

    @Test(.enabled(if: VMRestoreImageCacheTests.liveLookupEnabled, "Use AgentVM Prepare Proof."))
    func findsLatestCompatibleImageAndDownloadsSmallAppleFile() async throws {
        let latest = try await VMLatestRestoreImage.lookup()
        #expect(VMLatestRestoreImage.permitsDownload(from: latest.url))
        #expect(!latest.info.build.isEmpty)
        print("Apple offers \(latest.info.title) for this Mac.")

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

    private func offer() -> VMLatestRestoreImage {
        let version = OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0)
        let bounds = try! VMResourceBounds(
            minimum: VMResourceMinimum(cpuCount: 2, memoryBytes: 4 << 30),
            maximum: VMResourceMinimum(cpuCount: 8, memoryBytes: 32 << 30))
        return VMLatestRestoreImage(
            info: VMRestoreImageInfo(version: version, build: "26C62", resourceBounds: bounds),
            url: URL(string: "https://updates.cdn-apple.com/example.ipsw")!)
    }

    private func inspect(_ url: URL) throws -> VMRestoreImageInfo {
        let build = try String(contentsOf: url, encoding: .utf8)
        let fixture = offer().info
        return VMRestoreImageInfo(version: fixture.version, build: build, resourceBounds: fixture.resourceBounds)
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
