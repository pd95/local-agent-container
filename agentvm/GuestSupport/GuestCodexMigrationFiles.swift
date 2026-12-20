import CryptoKit
import Darwin
import Foundation

struct GuestCodexMigrationFiles {
    private struct Signature: Codable, Equatable {
        let size: Int64
        let digest: Data
    }

    private struct Manifest: Codable {
        let replacement: UUID
        let home: String
        let files: [String: Signature]
        let preferences: [String: String]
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
        var retiredOriginal = false
    }

    private static let rolloutFolders = ["sessions", "archived_sessions"]
    private static let singleFiles = ["session_index.jsonl"]
    private static let maxFiles = 100_000
    private static let maxBytes: Int64 = 32 * 1024 * 1024 * 1024
    private static let manifestName = "manifest.json"
    private static let markerName = ".agentvm-codex-migration"

    let home: URL
    let payload: URL
    let request: GuestCodexMigration.Request
    var requireQuiescence: () throws -> Void = {}

    func export() throws {
        try requireQuiescence()
        guard try kind(home) == S_IFDIR else { throw GuestCodexMigration.Failure(.noCodexHome) }
        let homeIdentity = try localIdentity(home)
        let work = home.deletingLastPathComponent().appending(path: ".agentvm-codex-export-\(request.id)")
        try GuestCodexMigration.makeDirectory(work)
        defer { try? FileManager.default.removeItem(at: work) }
        let output = payload.deletingLastPathComponent().appending(path: "export-\(request.id)")
        try GuestCodexMigration.makeDirectory(output)
        defer { try? FileManager.default.removeItem(at: output) }
        let before = try inventory(of: home)
        let originalConfig = try configuration(in: home)
        try requireDefaultLocations(originalConfig)
        let sidecars = try sidecarSignatures()
        let indexed = before[GuestCodexDatabase.state] != nil
        if !indexed && before.keys.contains(where: { $0.contains("/") }) {
            throw GuestCodexMigration.Failure(.unsupportedHistory)
        }
        var rolloutPaths: [String] = []
        for (path, signature) in before.sorted(by: { $0.key < $1.key }) {
            let source = home.appending(path: path)
            let destination = output.appending(path: path)
            if GuestCodexDatabase.names.contains(path) {
                let local = work.appending(path: path)
                try copyFile(source, beneath: home, to: local, matching: signature)
                for suffix in ["-wal", "-journal"] {
                    if let snapshot = sidecars[path + suffix] {
                        try copyFile(
                            home.appending(path: path + suffix), beneath: home,
                            to: work.appending(path: path + suffix), matching: snapshot)
                    }
                }
                let sanitized = work.appending(path: "sanitized-\(path)")
                rolloutPaths += try GuestCodexDatabase.export(local, to: sanitized)
                let signature = try fileSignature(sanitized, beneath: work)
                try copyFile(sanitized, beneath: work, to: destination, matching: signature)
            } else {
                try copyFile(source, beneath: home, to: destination, matching: signature)
            }
        }
        let files = try inventory(of: output)
        let prefix = home.path + "/"
        guard rolloutPaths.count <= Self.maxFiles,
            rolloutPaths.allSatisfy({ path in
                guard path.hasPrefix(prefix) else { return false }
                let relative = String(path.dropFirst(prefix.count))
                return files[relative] != nil || files[relative + ".zst"] != nil
            })
        else { throw GuestCodexMigration.Failure(.unsupportedHistory) }
        if before[GuestCodexDatabase.state] != nil, before[GuestCodexDatabase.history] == nil,
            try GuestCodexDatabase.needsProjection(work.appending(path: "sanitized-\(GuestCodexDatabase.state)"))
        {
            throw GuestCodexMigration.Failure(.unsupportedHistory)
        }
        try requireQuiescence()
        guard try localIdentity(home) == homeIdentity, try inventory(of: home) == before,
            try configuration(in: home) == originalConfig,
            try sidecarSignatures() == sidecars
        else { throw GuestCodexMigration.Failure(.codexOpen) }
        let manifest = Manifest(
            replacement: request.replacement, home: home.path, files: files,
            preferences: GuestCodexPreferences.select(from: originalConfig))
        try GuestCodexMigration.write(manifest, to: output.appending(path: Self.manifestName))
        try FileManager.default.moveItem(at: output, to: payload)
    }

    func importData() throws {
        let marker = home.appending(path: Self.markerName)
        try requireQuiescence()
        if let previous = try? GuestCodexMigration.read(ImportMarker.self, at: marker),
            previous.replacement == request.replacement
        {
            try retireOriginal(previous, marker: marker)
            return
        }
        guard try kind(payload) == S_IFDIR else { throw GuestCodexMigration.Failure(.failed) }
        let manifest = try GuestCodexMigration.read(
            Manifest.self, at: payload.appending(path: Self.manifestName), limit: 32 * 1024 * 1024)
        guard manifest.replacement == request.replacement else { throw GuestCodexMigration.Failure(.failed) }
        guard manifest.home == home.path else { throw GuestCodexMigration.Failure(.differentAccount) }
        let inventory = try inventory(of: payload)
        guard inventory == manifest.files else { throw GuestCodexMigration.Failure(.failed) }
        let homeKind = try kind(home)
        guard homeKind == nil || homeKind == S_IFDIR else { throw GuestCodexMigration.Failure(.failed) }
        let targetIdentity = try directoryIdentities(home)
        try requireEmptyHistory()

        let localConfig = try configuration(in: home)
        try requireDefaultLocations(localConfig)
        let staging = importDirectory(request.id)
        try GuestCodexMigration.makeDirectory(staging)
        var published = false
        defer { if !published { try? FileManager.default.removeItem(at: staging) } }
        if homeKind != nil { try cloneDirectoryContents(home, to: staging, excluding: Set(Self.rolloutFolders)) }
        for name in GuestCodexDatabase.names where inventory[name] != nil {
            for suffix in ["-wal", "-shm", "-journal"] {
                let file = staging.appending(path: name + suffix)
                if try kind(file) != nil { try FileManager.default.removeItem(at: file) }
            }
        }
        for (path, signature) in inventory.sorted(by: { $0.key < $1.key }) {
            let destination = staging.appending(path: path)
            if try kind(destination) != nil { try FileManager.default.removeItem(at: destination) }
            try copyFile(payload.appending(path: path), beneath: payload, to: destination, matching: signature)
        }
        let config = GuestCodexPreferences.adding(manifest.preferences, to: localConfig)
        if config != localConfig {
            try Data(config.utf8).write(to: staging.appending(path: "config.toml"), options: .atomic)
        }
        let receipt = ImportMarker(
            replacement: request.replacement, operation: request.id,
            originalIdentity: try identityDigest(targetIdentity),
            originalRoot: targetIdentity[""]?.object)
        try GuestCodexMigration.write(receipt, to: staging.appending(path: Self.markerName))
        try requireQuiescence()
        try requireEmptyHistory()
        guard try directoryIdentities(home) == targetIdentity else {
            throw GuestCodexMigration.Failure(.codexOpen)
        }
        let operation = homeKind == nil ? RENAME_EXCL : RENAME_SWAP
        guard renamex_np(staging.path, home.path, UInt32(operation)) == 0 else {
            throw GuestCodexMigration.Failure(.failed)
        }
        published = true
        try retireOriginal(receipt, marker: marker)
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

    private func requireEmptyHistory() throws {
        for folder in Self.rolloutFolders {
            let directory = home.appending(path: folder)
            if try rolloutPaths(in: directory, prefix: folder, limit: 1).isEmpty == false {
                throw GuestCodexMigration.Failure(.existingHistory)
            }
        }
        for name in GuestCodexDatabase.names {
            let database = home.appending(path: name)
            if try kind(database) != nil, try GuestCodexDatabase.containsConversations(database) {
                throw GuestCodexMigration.Failure(.existingHistory)
            }
        }
        let index = home.appending(path: "session_index.jsonl")
        if try kind(index) != nil, try fileSignature(index, beneath: home).size > 0 {
            throw GuestCodexMigration.Failure(.existingHistory)
        }
    }

    private func inventory(of root: URL) throws -> [String: Signature] {
        var paths: [String] = []
        for folder in Self.rolloutFolders {
            paths += try rolloutPaths(in: root.appending(path: folder), prefix: folder, limit: Self.maxFiles)
        }
        for path in Self.singleFiles + GuestCodexDatabase.names where try kind(root.appending(path: path)) != nil {
            paths.append(path)
        }
        guard paths.count <= Self.maxFiles else { throw GuestCodexMigration.Failure(.unsupportedHistory) }
        var inventory: [String: Signature] = [:]
        var remaining = Self.maxBytes
        for path in paths {
            let signature = try fileSignature(root.appending(path: path), beneath: root)
            remaining -= signature.size
            guard remaining >= 0 else { throw GuestCodexMigration.Failure(.unsupportedHistory) }
            inventory[path] = signature
        }
        return inventory
    }

    private func rolloutPaths(in root: URL, prefix: String, limit: Int) throws -> [String] {
        guard let type = try kind(root) else { return [] }
        guard type == S_IFDIR else { throw GuestCodexMigration.Failure(.unsupportedHistory) }
        var folders = [(root, prefix)]
        var result: [String] = []
        var visited = 0
        while let (directory, relative) = folders.popLast() {
            let entries = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            for entry in entries {
                let name = entry.lastPathComponent
                visited += 1
                guard visited <= Self.maxFiles, !name.contains("\\"), !name.contains("\n") else {
                    throw GuestCodexMigration.Failure(.unsupportedHistory)
                }
                let path = "\(relative)/\(name)"
                let type = try kind(entry)
                if type == S_IFDIR {
                    folders.append((entry, path))
                } else if name.hasSuffix(".jsonl") || name.hasSuffix(".jsonl.zst") {
                    guard type == S_IFREG else { throw GuestCodexMigration.Failure(.unsupportedHistory) }
                    result.append(path)
                    if result.count == limit { return result }
                }
            }
        }
        return result
    }

    private func sidecarSignatures() throws -> [String: Signature] {
        var sidecars: [String: Signature] = [:]
        for db in GuestCodexDatabase.names {
            for suffix in ["-wal", "-journal"] {
                let name = db + suffix
                let file = home.appending(path: name)
                if try kind(file) != nil { sidecars[name] = try fileSignature(file, beneath: home) }
            }
        }
        return sidecars
    }

    private func configuration(in directory: URL) throws -> String {
        let file = directory.appending(path: "config.toml")
        guard try kind(file) != nil else { return "" }
        let (input, length) = try openFile(file, beneath: directory)
        defer { try? input.close() }
        if length == 0 { return "" }
        guard length <= 1_048_576, let data = try input.readToEnd(), data.count == length,
            let text = String(data: data, encoding: .utf8)
        else { throw GuestCodexMigration.Failure(.failed) }
        return text
    }

    private func requireDefaultLocations(_ config: String) throws {
        let environment = ProcessInfo.processInfo.environment
        for key in ["CODEX_HOME", "CODEX_SQLITE_HOME"] {
            if let value = environment[key], value != home.path {
                throw GuestCodexMigration.Failure(.unsupportedHistory)
            }
        }
        let locationKey = #"(?m)^\h*(?:sqlite_home|"sqlite_home"|'sqlite_home')\h*="#
        if config.range(of: locationKey, options: .regularExpression) != nil {
            throw GuestCodexMigration.Failure(.unsupportedHistory)
        }
    }

    private func kind(_ path: URL) throws -> mode_t? {
        var statResult = stat()
        if lstat(path.path, &statResult) == 0 { return statResult.st_mode & S_IFMT }
        if errno == ENOENT { return nil }
        throw GuestCodexMigration.Failure(.failed)
    }

    private func openFile(_ path: URL, beneath root: URL) throws -> (FileHandle, Int64) {
        let prefix = root.path + "/"
        guard path.path.hasPrefix(prefix) else { throw GuestCodexMigration.Failure(.failed) }
        let parts = path.path.dropFirst(prefix.count).split(separator: "/").map(String.init)
        guard let name = parts.last, !parts.contains(".."), !parts.contains(".") else {
            throw GuestCodexMigration.Failure(.failed)
        }
        let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var directory = open(root.path, directoryFlags)
        guard directory >= 0 else { throw GuestCodexMigration.Failure(.failed) }
        defer { if directory >= 0 { close(directory) } }
        for part in parts.dropLast() {
            let child = openat(directory, part, directoryFlags)
            close(directory)
            directory = child
            guard directory >= 0 else { throw GuestCodexMigration.Failure(.unsupportedHistory) }
        }
        let raw = openat(directory, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        var statResult = stat()
        guard raw >= 0 else { throw GuestCodexMigration.Failure(.failed) }
        guard fstat(raw, &statResult) == 0, statResult.st_mode & S_IFMT == S_IFREG, statResult.st_nlink == 1,
            statResult.st_size <= Self.maxBytes
        else {
            close(raw)
            throw GuestCodexMigration.Failure(.unsupportedHistory)
        }
        return (FileHandle(fileDescriptor: raw, closeOnDealloc: true), statResult.st_size)
    }

    private func fileSignature(_ file: URL, beneath root: URL) throws -> Signature {
        try transfer(file, beneath: root, output: nil)
    }

    private func copyFile(_ source: URL, beneath root: URL, to destination: URL, matching expected: Signature) throws {
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let raw = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard raw >= 0 else { throw GuestCodexMigration.Failure(.failed) }
        let output = FileHandle(fileDescriptor: raw, closeOnDealloc: true)
        defer { try? output.close() }
        guard try transfer(source, beneath: root, output: output) == expected else {
            throw GuestCodexMigration.Failure(.failed)
        }
        try output.synchronize()
    }

    private func transfer(_ source: URL, beneath root: URL, output: FileHandle?) throws -> Signature {
        let (input, size) = try openFile(source, beneath: root)
        defer { try? input.close() }
        var digest = SHA256()
        var remaining = size
        while let block = try input.read(upToCount: 1024 * 1024), !block.isEmpty {
            remaining -= Int64(block.count)
            guard remaining >= 0 else { throw GuestCodexMigration.Failure(.codexOpen) }
            digest.update(data: block)
            try output?.write(contentsOf: block)
        }
        guard remaining == 0 else { throw GuestCodexMigration.Failure(.codexOpen) }
        return Signature(size: size, digest: Data(digest.finalize()))
    }

    private func localIdentity(_ file: URL) throws -> LocalIdentity {
        var value = stat()
        guard lstat(file.path, &value) == 0 else { throw GuestCodexMigration.Failure(.failed) }
        return .init(
            object: .init(device: value.st_dev, inode: value.st_ino, user: value.st_uid),
            mode: value.st_mode, size: value.st_size,
            modifiedSeconds: value.st_mtimespec.tv_sec, modifiedNanoseconds: value.st_mtimespec.tv_nsec)
    }

    private func directoryIdentities(_ directory: URL) throws -> [String: LocalIdentity] {
        guard try kind(directory) != nil else { return [:] }
        var pending = [(directory, "")]
        var result: [String: LocalIdentity] = [:]
        while let (file, relative) = pending.popLast() {
            guard result.count < Self.maxFiles else { throw GuestCodexMigration.Failure(.unsupportedHistory) }
            let identity = try localIdentity(file)
            result[relative] = identity
            if identity.mode & S_IFMT == S_IFDIR {
                let children = try FileManager.default.contentsOfDirectory(at: file, includingPropertiesForKeys: nil)
                pending += children.map { ($0, "\(relative)/\($0.lastPathComponent)") }
            }
        }
        return result
    }

    private func cloneDirectoryContents(_ source: URL, to destination: URL, excluding: Set<String> = []) throws {
        let manager = FileManager.default
        for entry in try manager.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)
        where !excluding.contains(entry.lastPathComponent) {
            let copy = destination.appending(path: entry.lastPathComponent)
            switch try kind(entry) {
            case S_IFDIR:
                try GuestCodexMigration.makeDirectory(copy)
                try cloneDirectoryContents(entry, to: copy)
            case S_IFREG:
                if clonefile(entry.path, copy.path, UInt32(CLONE_NOFOLLOW)) != 0 {
                    try manager.copyItem(at: entry, to: copy)
                }
            case S_IFLNK:
                try manager.copyItem(at: entry, to: copy)
            default:
                // A background server's socket is transient.
                break
            }
        }
    }
}
