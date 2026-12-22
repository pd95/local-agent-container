import CryptoKit
import Darwin
import Foundation

struct GuestCodexMigrationFiles {
    private struct Signature: Codable, Equatable {
        let size: Int64
        let digest: Data
    }

    private struct Manifest: Codable {
        let format: Int
        let replacement: UUID
        let home: String
        let entries: [Entry]
        var exportID: UUID?
    }

    private struct Entry: Codable {
        let path: String
        let contents: Contents
    }

    private enum Contents: Codable {
        case directory
        case regular(Signature, executable: Bool)
        case symbolicLink(String)
    }

    private struct LocalIdentity: Codable, Equatable {
        let object: FileObject
        let mode: mode_t
        let size: Int64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
    }

    private struct FileObject: Codable, Equatable {
        let device: Int32
        let inode: UInt64
        let user: UInt32
    }

    private struct ImportMarker: Codable {
        let replacement: UUID
        let operation: UUID
        let originalIdentity: Data
        let originalRoot: FileObject?
        var format: Int? = GuestCodexMigration.currentFormat
        var retiredOriginal = false
        var request: GuestCodexMigration.Request?
        var captureID: UUID?
        var publishedRoot: FileObject?
    }

    private struct ImportStaging: Codable {
        let request: GuestCodexMigration.Request
        let operation: UUID
        var identity: FileObject?
        var captureID: UUID?
    }

    private static let rolloutFolders = ["sessions", "archived_sessions"]
    private static let maxFiles = 100_000
    private static let maxBytes: Int64 = 32 * 1024 * 1024 * 1024
    private static let manifestName = "manifest.json"
    private static let markerName = ".agentvm-codex-migration"
    private static let excluded = Set(["packages", markerName])
    private static let commandShimDirectories = ["tmp/arg0", "tmp/arg0-macos"]

    let home: URL
    let payload: URL
    let request: GuestCodexMigration.Request
    var requireQuiescence: () throws -> Void = {}
    var requireTargetSignedOut: () throws -> Void = {}
    var didPublishImport: () throws -> Void = {}

    func export() throws {
        if try kind(payload) != nil {
            let saved = try readManifest()
            guard request.canRecover, saved.exportID == request.id, saved.replacement == request.replacement,
                saved.home == home.path
            else { throw GuestCodexMigration.Failure(.oldCapture) }
            return
        }
        try requireQuiescence()
        guard try kind(home) == S_IFDIR else { throw GuestCodexMigration.Failure(.noCodexHome) }
        let before = try directoryIdentities(home, excluding: Self.excluded)
        let output = payload.deletingLastPathComponent().appending(path: "export-\(request.id)")
        if request.canRecover, try kind(output) == S_IFDIR { try FileManager.default.removeItem(at: output) }
        try GuestCodexMigration.makeDirectory(output)
        defer { try? FileManager.default.removeItem(at: output) }
        var entries: [Entry] = []
        var remaining = Self.maxBytes
        for (path, identity) in before.sorted(by: { $0.key < $1.key }) where !path.isEmpty {
            let contents: Contents
            switch identity.mode & S_IFMT {
            case S_IFDIR:
                contents = .directory
            case S_IFREG:
                guard identity.size >= 0, identity.size <= remaining else {
                    throw GuestCodexMigration.Failure(.unsupportedHistory)
                }
                let signature = try copyFile(
                    path, beneath: home, to: blob(entries.count, in: output), expected: identity)
                remaining -= signature.size
                contents = .regular(signature, executable: identity.mode & S_IXUSR != 0)
            case S_IFLNK:
                contents = try .symbolicLink(linkTarget(path, beneath: home))
            case S_IFSOCK:
                continue
            default:
                throw GuestCodexMigration.Failure(.unsupportedHistory)
            }
            entries.append(.init(path: path, contents: contents))
        }
        try requireQuiescence()
        guard try directoryIdentities(home, excluding: Self.excluded) == before
        else { throw GuestCodexMigration.Failure(.codexOpen) }
        let manifest = Manifest(
            format: GuestCodexMigration.currentFormat, replacement: request.replacement, home: home.path,
            entries: entries, exportID: request.id)
        let encoded = try JSONEncoder().encode(manifest)
        guard encoded.count <= Self.manifestLimit else { throw GuestCodexMigration.Failure(.unsupportedHistory) }
        try encoded.write(to: output.appending(path: Self.manifestName), options: .atomic)
        try FileManager.default.moveItem(at: output, to: payload)
    }

    func importData() throws {
        let marker = home.appending(path: Self.markerName)
        if let previous = try? GuestCodexMigration.read(ImportMarker.self, at: marker),
            previous.replacement == request.replacement, previous.format == GuestCodexMigration.currentFormat
        {
            if request.canRecover {
                try verifyCommittedImport(previous)
            } else {
                try retireOriginal(previous, marker: marker)
            }
            discardImportIntent(operation: previous.operation)
            return
        }
        try requireQuiescence()
        let manifest = try readManifest()
        guard manifest.replacement == request.replacement else { throw GuestCodexMigration.Failure(.oldCapture) }
        guard manifest.home == home.path else { throw GuestCodexMigration.Failure(.differentAccount) }
        try validate(manifest.entries)
        let homeKind = try kind(home)
        guard homeKind == nil || homeKind == S_IFDIR else { throw GuestCodexMigration.Failure(.failed) }
        let preflight = try directoryIdentities(home)
        try requireEmptyHistory(preflight)
        try requireCompatibleSignIn(entries: manifest.entries, target: preflight)
        // The sign-in probe can create the Codex home and tmp directory before its command shims run.
        let targetIdentity = try directoryIdentities(home)
        guard targetIdentity[""].map({ $0.mode & S_IFMT == S_IFDIR }) ?? true else {
            throw GuestCodexMigration.Failure(.failed)
        }
        try requireEmptyHistory(targetIdentity)

        let operation = try prepareImportStaging(captureID: manifest.exportID)
        let staging = importDirectory(operation)
        var published = false
        defer {
            if !published, (try? FileManager.default.removeItem(at: staging)) != nil {
                discardImportIntent(operation: operation)
            }
        }
        if targetIdentity["packages"] != nil {
            try clonePackageEntry(home.appending(path: "packages"), to: staging.appending(path: "packages"))
        }
        try assemble(manifest.entries, in: staging)
        let receipt = ImportMarker(
            replacement: request.replacement, operation: operation,
            originalIdentity: try identityDigest(targetIdentity),
            originalRoot: targetIdentity[""]?.object, request: request, captureID: manifest.exportID,
            publishedRoot: try localIdentity(staging).object)
        try GuestCodexMigration.write(receipt, to: staging.appending(path: Self.markerName))
        try requireQuiescence()
        try requireCompatibleSignIn(entries: manifest.entries, target: targetIdentity)
        let current = try directoryIdentities(home)
        try requireEmptyHistory(current)
        guard current == targetIdentity else {
            throw GuestCodexMigration.Failure(.codexOpen)
        }
        let flags = targetIdentity[""] == nil ? RENAME_EXCL : RENAME_SWAP
        guard renamex_np(staging.path, home.path, UInt32(flags)) == 0 else {
            throw GuestCodexMigration.Failure(.failed)
        }
        published = true
        try didPublishImport()
        if !request.canRecover { try retireOriginal(receipt, marker: marker) }
        discardImportIntent(operation: operation)
    }

    private func verifyCommittedImport(_ marker: ImportMarker) throws {
        let current = try localIdentity(home)
        guard current.mode & S_IFMT == S_IFDIR, current.object.user == geteuid(),
            current.object == marker.publishedRoot
        else { throw GuestCodexMigration.Failure(.preservedTarget) }
        if marker.request == request { return }
        // A retry after the VM stops can use a new request for the same captured data.
        guard let captureID = marker.captureID, let manifest = try? readManifest(),
            manifest.exportID == captureID, manifest.replacement == request.replacement, manifest.home == home.path
        else { throw GuestCodexMigration.Failure(.preservedTarget) }
    }

    private func readManifest() throws -> Manifest {
        guard try kind(payload) == S_IFDIR else { throw GuestCodexMigration.Failure(.failed) }
        let manifest = try GuestCodexMigration.read(
            Manifest.self, at: payload.appending(path: Self.manifestName), limit: Self.manifestLimit)
        guard manifest.format == GuestCodexMigration.currentFormat else {
            throw GuestCodexMigration.Failure(.oldCapture)
        }
        return manifest
    }

    private var importIntent: URL {
        home.deletingLastPathComponent().appending(path: ".agentvm-codex-stage-\(request.stagingOrigin.id).json")
    }

    private func readImportIntent() throws -> ImportStaging {
        guard let (file, size) = try? GuestDeveloperToolsJob.openFile(importIntent) else {
            throw GuestCodexMigration.Failure(.preservedTarget)
        }
        defer { try? file.close() }
        var info = stat()
        guard fstat(file.fileDescriptor, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
            info.st_mode & 0o022 == 0, size <= 4096, let data = try file.read(upToCount: 4097), data.count == size,
            let saved = try? JSONDecoder().decode(ImportStaging.self, from: data),
            saved.request.canRecover, saved.request.format == GuestCodexMigration.currentFormat,
            saved.request.role == .import, saved.request.replacement == request.replacement,
            saved.request.stagingOrigin == request.stagingOrigin
        else { throw GuestCodexMigration.Failure(.preservedTarget) }
        return saved
    }

    private func discardImportIntent(operation: UUID) {
        guard request.canRecover, (try? readImportIntent().operation) == operation else { return }
        try? FileManager.default.removeItem(at: importIntent)
    }

    private func prepareImportStaging(captureID: UUID?) throws -> UUID {
        guard request.canRecover else {
            try GuestCodexMigration.makeDirectory(importDirectory(request.id))
            return request.id
        }
        var intent: ImportStaging
        if try kind(importIntent) == nil {
            intent = ImportStaging(request: request, operation: UUID(), captureID: captureID)
            try GuestCodexMigration.write(intent, to: importIntent)
        } else {
            intent = try readImportIntent()
            guard intent.request == request || captureID != nil,
                intent.captureID == nil || intent.captureID == captureID
            else { throw GuestCodexMigration.Failure(.preservedTarget) }
        }
        let staging = importDirectory(intent.operation)
        if try kind(staging) != nil {
            let current = try localIdentity(staging)
            guard current.mode & S_IFMT == S_IFDIR, current.mode & 0o077 == 0, current.object.user == geteuid() else {
                throw GuestCodexMigration.Failure(.preservedTarget)
            }
            let children = try FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil)
            guard intent.identity == current.object || (intent.identity == nil && children.isEmpty) else {
                // After a swap this pathname may contain the replacement's original home. Preserve it.
                throw GuestCodexMigration.Failure(.preservedTarget)
            }
            let marker = staging.appending(path: Self.markerName)
            if try kind(marker) != nil {
                guard let staged = try? GuestCodexMigration.read(ImportMarker.self, at: marker),
                    staged.captureID == captureID, staged.operation == intent.operation,
                    staged.publishedRoot == current.object, staged.replacement == request.replacement
                else { throw GuestCodexMigration.Failure(.preservedTarget) }
            }
            if intent.captureID == nil, captureID != nil {
                intent.captureID = captureID
                try GuestCodexMigration.write(intent, to: importIntent)
            }
            for child in children { try FileManager.default.removeItem(at: child) }
        } else {
            // Reserve the new directory before giving it any contents.
            if intent.identity != nil {
                intent.identity = nil
                try GuestCodexMigration.write(intent, to: importIntent)
            }
            try GuestCodexMigration.makeDirectory(staging)
        }
        intent.identity = try localIdentity(staging).object
        intent.captureID = captureID
        try GuestCodexMigration.write(intent, to: importIntent)
        return intent.operation
    }

    private func importDirectory(_ operation: UUID) -> URL {
        home.deletingLastPathComponent().appending(path: ".agentvm-codex-import-\(operation)")
    }

    private func retireOriginal(_ receipt: ImportMarker, marker: URL) throws {
        let retired = importDirectory(receipt.operation)
        let retiredExists = try kind(retired) != nil
        if !receipt.retiredOriginal {
            guard retiredExists == (receipt.originalRoot != nil),
                try identityDigest(directoryIdentities(retired)) == receipt.originalIdentity
            else {
                throw GuestCodexMigration.Failure(.preservedTarget)
            }
            var completed = receipt
            completed.retiredOriginal = true
            try GuestCodexMigration.write(completed, to: marker)
        }
        if retiredExists {
            let root = try localIdentity(retired)
            guard root.mode & S_IFMT == S_IFDIR, root.object == receipt.originalRoot, root.object.user == geteuid()
            else { throw GuestCodexMigration.Failure(.preservedTarget) }
            try FileManager.default.removeItem(at: retired)
        }
    }

    private func identityDigest(_ identities: [String: LocalIdentity]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        // APFS can update root directory metadata during a swap. Retirement checks the root object separately.
        let contents = identities.filter { !$0.key.isEmpty }
        return Data(SHA256.hash(data: try encoder.encode(contents)))
    }

    private static let manifestLimit = 32 * 1024 * 1024

    private func blob(_ index: Int, in directory: URL) -> URL {
        directory.appending(path: "file-\(index)")
    }

    private func validate(_ entries: [Entry]) throws {
        guard entries.count <= Self.maxFiles else { throw GuestCodexMigration.Failure(.unsupportedHistory) }
        var directories = Set([""])
        var previous: String?
        var remaining = Self.maxBytes
        for entry in entries {
            let parts = try components(entry.path)
            guard let root = parts.first,
                !Self.excluded.contains(where: { $0.caseInsensitiveCompare(root) == .orderedSame }),
                previous.map({ $0 < entry.path }) ?? true,
                directories.contains(parts.dropLast().joined(separator: "/"))
            else { throw GuestCodexMigration.Failure(.failed) }
            previous = entry.path
            switch entry.contents {
            case .directory:
                directories.insert(entry.path)
            case .regular(let signature, _):
                guard signature.size >= 0, signature.size <= remaining, signature.digest.count == 32 else {
                    throw GuestCodexMigration.Failure(.failed)
                }
                remaining -= signature.size
            case .symbolicLink(let target):
                guard !target.isEmpty, target.utf8.count < Int(MAXPATHLEN), !target.utf8.contains(0) else {
                    throw GuestCodexMigration.Failure(.failed)
                }
            }
        }
    }

    private func assemble(_ entries: [Entry], in staging: URL) throws {
        var links: [(URL, String)] = []
        for (index, entry) in entries.enumerated() where !Self.isCommandShimPath(entry.path) {
            let destination = staging.appending(path: entry.path)
            switch entry.contents {
            case .directory:
                try GuestCodexMigration.makeDirectory(destination)
            case .regular(let signature, let executable):
                let source = blob(index, in: payload)
                let copied = try copyFile(
                    source.lastPathComponent, beneath: payload, to: destination,
                    requiredSize: signature.size, executable: executable)
                guard copied == signature else { throw GuestCodexMigration.Failure(.failed) }
            case .symbolicLink(let target):
                links.append((destination, target))
            }
        }
        // Parents are declared directories and links only appear after all file writes.
        for (path, target) in links {
            guard symlink(target, path.path) == 0 else { throw GuestCodexMigration.Failure(.failed) }
        }
    }

    private func requireEmptyHistory(_ target: [String: LocalIdentity]) throws {
        for (path, identity) in target where !path.isEmpty {
            let key = path.lowercased()
            let type = identity.mode & S_IFMT
            if Self.rolloutFolders.contains(key), type != S_IFDIR {
                throw GuestCodexMigration.Failure(.existingHistory)
            }
            if Self.rolloutFolders.contains(where: { key.hasPrefix($0 + "/") }),
                type == S_IFLNK || (type == S_IFREG && (key.hasSuffix(".jsonl") || key.hasSuffix(".jsonl.zst")))
            {
                throw GuestCodexMigration.Failure(.existingHistory)
            }
            if key == "session_index.jsonl", type != S_IFREG || identity.size > 0 {
                throw GuestCodexMigration.Failure(.existingHistory)
            }
            if GuestCodexDatabase.isHistoryStore(key),
                (try? GuestCodexDatabase.containsConversations(home.appending(path: path))) != false
            {
                throw GuestCodexMigration.Failure(.existingHistory)
            }
        }
    }

    private func requireCompatibleSignIn(entries: [Entry], target: [String: LocalIdentity]) throws {
        let keys = target.keys.filter { $0.caseInsensitiveCompare("auth.json") == .orderedSame }
        guard let key = keys.first, let existing = target[key] else {
            try requireTargetSignedOut()
            return
        }
        let incoming = entries.filter { $0.path.caseInsensitiveCompare("auth.json") == .orderedSame }
        guard keys.count == 1, incoming.count == 1, case .regular(let signature, _)? = incoming.first?.contents,
            let current = try? transfer(key, beneath: home, output: nil, expected: existing),
            current == signature
        else { throw GuestCodexMigration.Failure(.existingSignIn) }
    }

    private func kind(_ path: URL) throws -> mode_t? {
        var statResult = stat()
        if lstat(path.path, &statResult) == 0 { return statResult.st_mode & S_IFMT }
        if errno == ENOENT { return nil }
        throw GuestCodexMigration.Failure(.failed)
    }

    private func components(_ path: String) throws -> [String] {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !path.utf8.contains(0), path.utf8.count < Int(MAXPATHLEN),
            parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
        else { throw GuestCodexMigration.Failure(.failed) }
        return parts
    }

    private func openDirectory(_ root: URL, parents: ArraySlice<String>) throws -> Int32 {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var descriptor = open(root.path, flags)
        guard descriptor >= 0 else { throw GuestCodexMigration.Failure(.failed) }
        for part in parents {
            let child = openat(descriptor, part, flags)
            close(descriptor)
            guard child >= 0 else { throw GuestCodexMigration.Failure(.failed) }
            descriptor = child
        }
        return descriptor
    }

    private func children(of path: String, beneath root: URL) throws -> [(String, LocalIdentity)] {
        let parts = path.isEmpty ? [] : try components(path)
        let descriptor = try openDirectory(root, parents: parts[...])
        guard let stream = fdopendir(descriptor) else {
            close(descriptor)
            throw GuestCodexMigration.Failure(.failed)
        }
        defer { closedir(stream) }
        var children: [(String, LocalIdentity)] = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw GuestCodexMigration.Failure(.failed) }
                return children
            }
            let bytes = withUnsafeBytes(of: entry.pointee.d_name) { Array($0.prefix { $0 != 0 }) }
            guard let name = String(bytes: bytes, encoding: .utf8) else {
                throw GuestCodexMigration.Failure(.unsupportedHistory)
            }
            if name == "." || name == ".." { continue }
            guard children.count < Self.maxFiles else { throw GuestCodexMigration.Failure(.unsupportedHistory) }
            var metadata = stat()
            guard fstatat(descriptor, name, &metadata, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw GuestCodexMigration.Failure(.codexOpen)
            }
            children.append((name, identity(of: metadata)))
        }
    }

    private func linkTarget(_ path: String, beneath root: URL) throws -> String {
        let parts = try components(path)
        let directory = try openDirectory(root, parents: parts.dropLast())
        defer { close(directory) }
        var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
        let count = buffer.withUnsafeMutableBytes {
            readlinkat(directory, parts[parts.count - 1], $0.baseAddress, $0.count)
        }
        guard count > 0, count < buffer.count, let target = String(bytes: buffer.prefix(count), encoding: .utf8)
        else { throw GuestCodexMigration.Failure(.unsupportedHistory) }
        return target
    }

    private func copyFile(
        _ source: String, beneath root: URL, to destination: URL, expected: LocalIdentity? = nil,
        requiredSize: Int64? = nil, executable: Bool = false
    ) throws -> Signature {
        let mode: mode_t = executable ? 0o700 : 0o600
        let raw = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
        guard raw >= 0 else { throw GuestCodexMigration.Failure(.failed) }
        let output = FileHandle(fileDescriptor: raw, closeOnDealloc: true)
        defer { try? output.close() }
        let copied = try transfer(source, beneath: root, output: output, expected: expected, requiredSize: requiredSize)
        try output.synchronize()
        return copied
    }

    private func transfer(
        _ path: String, beneath root: URL, output: FileHandle?, expected: LocalIdentity?, requiredSize: Int64? = nil
    ) throws -> Signature {
        let parts = try components(path)
        let directory = try openDirectory(root, parents: parts.dropLast())
        defer { close(directory) }
        let raw = openat(directory, parts[parts.count - 1], O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard raw >= 0 else { throw GuestCodexMigration.Failure(.failed) }
        let input = FileHandle(fileDescriptor: raw, closeOnDealloc: true)
        defer { try? input.close() }
        var metadata = stat()
        guard fstat(raw, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
            0...Self.maxBytes ~= metadata.st_size,
            metadata.st_nlink == 1 || (expected != nil && metadata.st_uid == geteuid())
        else { throw GuestCodexMigration.Failure(.unsupportedHistory) }
        let before = identity(of: metadata)
        if let expected, before != expected { throw GuestCodexMigration.Failure(.codexOpen) }
        if let requiredSize, before.size != requiredSize { throw GuestCodexMigration.Failure(.failed) }
        var digest = SHA256()
        var remaining = before.size
        while let block = try input.read(upToCount: 1024 * 1024), !block.isEmpty {
            remaining -= Int64(block.count)
            guard remaining >= 0 else { throw GuestCodexMigration.Failure(.codexOpen) }
            digest.update(data: block)
            try output?.write(contentsOf: block)
        }
        guard remaining == 0, fstat(raw, &metadata) == 0, identity(of: metadata) == before else {
            throw GuestCodexMigration.Failure(.codexOpen)
        }
        return Signature(size: before.size, digest: Data(digest.finalize()))
    }

    private func localIdentity(_ file: URL) throws -> LocalIdentity {
        var value = stat()
        guard lstat(file.path, &value) == 0 else { throw GuestCodexMigration.Failure(.failed) }
        return identity(of: value)
    }

    private func identity(of value: stat) -> LocalIdentity {
        return .init(
            object: .init(device: value.st_dev, inode: value.st_ino, user: value.st_uid),
            mode: value.st_mode, size: value.st_size,
            modifiedSeconds: value.st_mtimespec.tv_sec, modifiedNanoseconds: value.st_mtimespec.tv_nsec)
    }

    private func directoryIdentities(_ directory: URL, excluding: Set<String> = []) throws -> [String: LocalIdentity] {
        guard try kind(directory) != nil else { return [:] }
        var pending = [("", try localIdentity(directory))]
        var result: [String: LocalIdentity] = [:]
        while let (path, identity) = pending.popLast() {
            guard result.count < Self.maxFiles else { throw GuestCodexMigration.Failure(.unsupportedHistory) }
            result[path] = identity
            if identity.mode & S_IFMT == S_IFDIR {
                for (name, child) in try children(of: path, beneath: directory) {
                    let childPath = path.isEmpty ? name : "\(path)/\(name)"
                    if excluding.contains(childPath) || Self.isCommandShimPath(childPath) { continue }
                    guard result.count + pending.count < Self.maxFiles else {
                        throw GuestCodexMigration.Failure(.unsupportedHistory)
                    }
                    pending.append((childPath, child))
                }
            }
        }
        return result
    }

    private static func isCommandShimPath(_ path: String) -> Bool {
        let path = path.lowercased()
        return commandShimDirectories.contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    private func clonePackageEntry(_ source: URL, to destination: URL) throws {
        let manager = FileManager.default
        switch try kind(source) {
        case S_IFDIR:
            try GuestCodexMigration.makeDirectory(destination)
            for child in try manager.contentsOfDirectory(at: source, includingPropertiesForKeys: nil) {
                try clonePackageEntry(child, to: destination.appending(path: child.lastPathComponent))
            }
        case S_IFREG:
            if clonefile(source.path, destination.path, UInt32(CLONE_NOFOLLOW)) != 0 {
                try manager.copyItem(at: source, to: destination)
            }
        case S_IFLNK:
            try manager.copyItem(at: source, to: destination)
        default:
            throw GuestCodexMigration.Failure(.unsupportedHistory)
        }
    }
}
