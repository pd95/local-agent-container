import Darwin
import Foundation

@MainActor
struct VMRestoreImageCache {
    enum Activity {
        case downloading(VMRestoreImageDownload.Progress)
        case inspecting
    }

    typealias Download = (URL, URL, @escaping VMRestoreImageDownload.Report) async throws -> Void

    let library: VMLibrary
    var inspect: (URL) async throws -> VMRestoreImageInfo = VMRestoreImageInfo.load
    var download: Download = VMRestoreImageDownload.fetch

    var directory: URL { library.root.appending(path: "installers", directoryHint: .isDirectory) }

    func cachedImage(for offer: VMLatestRestoreImage) async throws -> URL? {
        let destination = try cacheLocation(for: offer.info.build)
        guard let identity = try cacheIdentity(of: destination) else { return nil }
        do {
            let information = try await inspect(destination)
            try Task.checkCancellation()
            guard information.build == offer.info.build, try cacheIdentity(of: destination) == identity else {
                return nil
            }
            return destination
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            return nil
        }
    }

    func acquire(_ offer: VMLatestRestoreImage, report: @escaping @MainActor (Activity) -> Void) async throws -> URL {
        let destination = try cacheLocation(for: offer.info.build)
        let files = FileManager.default
        for parent in [library.root, directory] {
            try files.createDirectory(
                at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try library.requireOwnedDirectory(parent)
        }
        let lock = try VMFileLock(at: directory.appending(path: ".\(offer.info.build).lock"))
        defer { lock.release() }
        try Task.checkCancellation()
        let original = try cacheIdentity(of: destination)
        if let cached = try await cachedImage(for: offer) { return cached }

        let staging = directory.appending(path: ".incoming-\(UUID().uuidString)", directoryHint: .isDirectory)
        try files.createDirectory(
            at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: staging) }
        let temporary = staging.appending(path: "restore.ipsw")
        try await download(offer.url, temporary) { report(.downloading($0)) }
        try Task.checkCancellation()
        let transferred = try imageIdentity(at: temporary)
        report(.inspecting)
        guard try await inspect(temporary).build == offer.info.build, try imageIdentity(at: temporary) == transferred
        else {
            throw AgentVMError("The downloaded restore image has a different build than Apple listed.")
        }
        try Task.checkCancellation()

        // Keep the old cache entry until a compatible replacement is ready.
        guard try cacheIdentity(of: destination) == original else {
            if let cached = try await cachedImage(for: offer) { return cached }
            throw AgentVMError("The restore image cache changed during the download.")
        }
        let result =
            original == nil
            ? renamex_np(temporary.path, destination.path, UInt32(RENAME_EXCL))
            : rename(temporary.path, destination.path)
        guard result == 0 else {
            throw AgentVMError("Could not save the verified restore image: \(String(cString: strerror(errno)))")
        }
        return destination
    }

    private func cacheLocation(for build: String) throws -> URL {
        let bytes = build.utf8
        let safe = bytes.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
        }
        guard safe, !bytes.isEmpty, bytes.count <= 32 else {
            throw AgentVMError("Apple returned an invalid restore image build number.")
        }
        return directory.appending(path: "macOS-\(build).ipsw")
    }

    private func cacheIdentity(of url: URL) throws -> VMFileIdentity? {
        var info = stat()
        if lstat(url.path, &info) == -1, errno == ENOENT { return nil }
        try library.requireOwnedDirectory(library.root)
        try library.requireOwnedDirectory(directory)
        return try imageIdentity(at: url)
    }

    private func imageIdentity(at url: URL) throws -> VMFileIdentity {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
            info.st_mode & 0o022 == 0
        else { throw AgentVMError("The restore image must be a regular file owned by this macOS user.") }
        return try VMFileIdentity(of: url)
    }
}
