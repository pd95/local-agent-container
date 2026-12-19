import Darwin
import Foundation

@MainActor
struct VMRestoreImageCache {
    enum Activity {
        case downloading(VMRestoreImageDownload.Progress)
        case inspecting
    }

    struct Entry: Identifiable {
        let url: URL
        let info: VMRestoreImageInfo
        let allocatedBytes: Int?
        let identity: VMFileIdentity

        var id: URL { url }
    }

    typealias Download = (VMRestoreImageOffer, URL, @escaping VMRestoreImageDownload.Report) async throws -> Void

    let library: VMLibrary
    var inspect: (URL) async throws -> VMRestoreImageInfo = VMRestoreImageInfo.load
    var download: Download = { offer, destination, report in
        try await VMRestoreImageDownload.fetch(
            from: offer.url, to: destination, requiredHost: offer.requiredDownloadHost, report: report)
    }

    var directory: URL { library.root.appending(path: "installers", directoryHint: .isDirectory) }

    func cachedImage(for offer: VMRestoreImageOffer) async throws -> URL? {
        let destination = try cacheLocation(for: offer.build)
        guard let entry = try await verifiedEntry(at: destination, build: offer.build), offer.matches(entry.info) else {
            return nil
        }
        return entry.url
    }

    func availableImages() async throws -> [Entry] {
        try library.requireAvailableLocation()
        var statInfo = stat()
        if lstat(library.root.path, &statInfo) == -1, errno == ENOENT { return [] }
        try library.requireOwnedDirectory(library.root)
        if lstat(directory.path, &statInfo) == -1, errno == ENOENT { return [] }
        try library.requireOwnedDirectory(directory)
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        var entries: [Entry] = []
        for name in names {
            try Task.checkCancellation()
            guard let build = Self.cachedBuild(from: name) else { continue }
            let location = directory.appending(path: name)
            do {
                if let entry = try await verifiedEntry(at: location, build: build) { entries.append(entry) }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                continue
            }
        }
        try Task.checkCancellation()
        try library.requireOwnedDirectory(library.root)
        try library.requireOwnedDirectory(directory)
        return entries.sorted { $0.info.title.compare($1.info.title, options: .numeric) == .orderedDescending }
    }

    private func verifiedEntry(at destination: URL, build: String) async throws -> Entry? {
        guard let identity = try cacheIdentity(of: destination) else { return nil }
        do {
            let information = try await inspect(destination)
            try Task.checkCancellation()
            let sizes = try? destination.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey])
            guard information.build == build, try cacheIdentity(of: destination) == identity else {
                return nil
            }
            let allocatedBytes = sizes?.totalFileAllocatedSize ?? sizes?.fileAllocatedSize
            return Entry(url: destination, info: information, allocatedBytes: allocatedBytes, identity: identity)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            return nil
        }
    }

    func acquire(_ offer: VMRestoreImageOffer, report: @escaping @MainActor (Activity) -> Void) async throws -> URL {
        guard offer.hasValidDownloadURL else { throw AgentVMError("The restore image requires a secure download URL.") }
        let destination = try cacheLocation(for: offer.build)
        let files = FileManager.default
        try library.prepareRoot()
        if mkdir(directory.path, 0o700) != 0, errno != EEXIST {
            throw AgentVMError("Could not create the restore image cache: \(String(cString: strerror(errno)))")
        }
        try library.requireOwnedDirectory(directory)
        let lock = try lockBuild(offer.build)
        defer { lock.release() }
        try Task.checkCancellation()
        let original = try cacheIdentity(of: destination)
        if let cached = try await cachedImage(for: offer) { return cached }

        let staging = directory.appending(path: ".incoming-\(UUID().uuidString)", directoryHint: .isDirectory)
        try files.createDirectory(
            at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: staging) }
        let temporary = staging.appending(path: "restore.ipsw")
        try await download(offer, temporary) { report(.downloading($0)) }
        try Task.checkCancellation()
        let transferred = try imageIdentity(at: temporary)
        report(.inspecting)
        guard try await offer.matches(inspect(temporary)), try imageIdentity(at: temporary) == transferred
        else {
            throw AgentVMError("The downloaded restore image does not match the version and build Apple listed.")
        }
        try Task.checkCancellation()

        // Keep the old cache entry until a compatible replacement is ready.
        guard try cacheIdentity(of: destination) == original else {
            if let cached = try await cachedImage(for: offer) { return cached }
            throw AgentVMError("The restore image cache changed during the download.")
        }
        let replacementLease: VMRestoreImageFileLease?
        if let original {
            let lease = try VMRestoreImageFileLease(destination, access: .change)
            guard lease.holds(original), try cacheIdentity(of: destination) == original else {
                throw AgentVMError("The restore image cache changed during the download.")
            }
            replacementLease = lease
        } else {
            replacementLease = nil
        }
        defer { replacementLease?.release() }
        let result =
            original == nil
            ? renamex_np(temporary.path, destination.path, UInt32(RENAME_EXCL))
            : rename(temporary.path, destination.path)
        guard result == 0 else {
            throw AgentVMError("Could not save the verified restore image: \(String(cString: strerror(errno)))")
        }
        return destination
    }

    func manages(_ url: URL) -> Bool {
        guard url.isFileURL, let build = Self.cachedBuild(from: url.lastPathComponent),
            let destination = try? cacheLocation(for: build)
        else { return false }
        return url.standardizedFileURL.path == destination.standardizedFileURL.path
    }

    func moveToTrash(
        _ entry: Entry,
        move: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
    ) throws {
        let destination = try cacheLocation(for: entry.info.build)
        guard entry.url.isFileURL, entry.url.standardizedFileURL.path == destination.standardizedFileURL.path else {
            throw AgentVMError("Only images in the AgentVM installer cache can be moved to Trash here.")
        }
        guard try cacheIdentity(of: destination) == entry.identity else {
            throw AgentVMError("The cached restore image changed. Refresh the list and try again.")
        }
        let lock = try lockBuild(entry.info.build)
        defer { lock.release() }
        let lease = try VMRestoreImageFileLease(destination, access: .change)
        defer { lease.release() }
        guard lease.holds(entry.identity), try cacheIdentity(of: destination) == entry.identity else {
            throw AgentVMError("The cached restore image changed. Refresh the list and try again.")
        }
        try move(destination)
    }

    private func lockBuild(_ build: String) throws -> VMFileLock {
        try VMFileLock(at: directory.appending(path: ".\(build).lock"))
    }

    private func cacheLocation(for build: String) throws -> URL {
        guard Self.isSafeBuild(build) else {
            throw AgentVMError("Apple returned an invalid restore image build number.")
        }
        return directory.appending(path: "macOS-\(build).ipsw")
    }

    private nonisolated static func isSafeBuild(_ build: String) -> Bool {
        let bytes = build.utf8
        guard !bytes.isEmpty, bytes.count <= 32 else { return false }
        return bytes.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
        }
    }

    private nonisolated static func cachedBuild(from name: String) -> String? {
        guard name.hasPrefix("macOS-"), name.hasSuffix(".ipsw") else { return nil }
        let build = String(name.dropFirst("macOS-".count).dropLast(".ipsw".count))
        return isSafeBuild(build) ? build : nil
    }

    nonisolated static func recognizesCatalog(in library: VMLibrary) throws -> Bool {
        let folder = library.root.appending(path: "installers", directoryHint: .isDirectory)
        try library.requireOwnedDirectory(folder)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0 != ".DS_Store" }
        guard !names.isEmpty else { return false }
        return names.allSatisfy { name in
            let isBuildLock =
                name.hasPrefix(".") && name.hasSuffix(".lock")
                && isSafeBuild(String(name.dropFirst().dropLast(".lock".count)))
            return (cachedBuild(from: name) != nil || isBuildLock) && isOwnedCacheFile(folder.appending(path: name))
        }
    }

    private func cacheIdentity(of url: URL) throws -> VMFileIdentity? {
        try library.requireAvailableLocation()
        var info = stat()
        if lstat(url.path, &info) == -1, errno == ENOENT { return nil }
        try library.requireOwnedDirectory(library.root)
        try library.requireOwnedDirectory(directory)
        return try imageIdentity(at: url)
    }

    private func imageIdentity(at url: URL) throws -> VMFileIdentity {
        guard Self.isOwnedCacheFile(url) else {
            throw AgentVMError("The restore image must be a regular file owned by this macOS user.")
        }
        return try VMFileIdentity(of: url)
    }

    private nonisolated static func isOwnedCacheFile(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_uid == geteuid()
            && info.st_mode & 0o022 == 0
    }
}
