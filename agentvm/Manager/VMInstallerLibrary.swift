import CryptoKit
import Darwin
import Foundation

struct VMInstallerLibrary: Sendable {
    let library: VMLibrary

    var directory: URL { library.root.appending(path: "Software", directoryHint: .isDirectory) }

    func prepare() throws {
        try library.prepareRoot()
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try library.requireOwnedDirectory(directory)
    }

    func catalog() throws -> [GuestInstallerItem] {
        try entries().map(\.item).sorted(by: GuestInstallerItem.precedes)
    }

    func importInstaller(_ source: URL) throws -> GuestInstallerItem {
        try prepare()
        let original = try entry(at: source)
        let product = directory.appending(path: "Codex CLI", directoryHint: .isDirectory)
        let folder = product.appending(path: original.item.version ?? "Unversioned", directoryHint: .isDirectory)
        for path in [product, folder] {
            try FileManager.default.createDirectory(
                at: path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try library.requireOwnedDirectory(path)
        }
        let temporary = folder.appending(path: ".import-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try copy(original, to: temporary)
        let destination = folder.appending(path: original.item.name)
        if renamex_np(temporary.path, destination.path, UInt32(RENAME_EXCL)) == 0 {
            return try entry(at: destination).item
        }
        guard errno == EEXIST else { throw AgentVMError("Could not publish the installer.") }
        let unique = folder.appending(path: "\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: unique, withIntermediateDirectories: false)
        let alternate = unique.appending(path: original.item.name)
        guard renamex_np(temporary.path, alternate.path, UInt32(RENAME_EXCL)) == 0 else {
            throw AgentVMError("Could not publish the installer.")
        }
        return try entry(at: alternate).item
    }

    func stage(_ id: String, at destination: URL) throws -> GuestDeveloperToolsJob.Media {
        guard GuestDeveloperToolsJob.isDigest(id), let selected = try entries().first(where: { $0.item.id == id })
        else { throw AgentVMError("This installer changed or disappeared. Refresh and choose again.") }
        let file = destination.appending(path: "codex.tar.gz")
        try copy(selected, to: file)
        let (input, bytes) = try GuestDeveloperToolsJob.openFile(file)
        defer { try? input.close() }
        let digest = try GuestDeveloperToolsJob.digest(of: input, bytes: bytes)
        return .init(tool: .codex, format: "tar.gz", bytes: bytes, digest: digest)
    }

    private struct Entry {
        let item: GuestInstallerItem
        let url: URL
        let identity: Identity
    }

    private struct Identity: Encodable, Equatable {
        let file: VMFileIdentity
        let changed: Int
        let nanoseconds: Int

        init(_ url: URL) throws {
            file = try VMFileIdentity(of: url)
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw AgentVMError("The installer disappeared.") }
            changed = info.st_ctimespec.tv_sec
            nanoseconds = info.st_ctimespec.tv_nsec
        }
    }

    private func entries() throws -> [Entry] {
        try prepare()
        var results: [Entry] = []
        var folders = [directory]
        while let folder = folders.popLast() {
            try Task.checkCancellation()
            try library.requireOwnedDirectory(folder)
            let children = try FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            for child in children {
                guard let status = try? VMInstallerFolderCopy.sourceStatus(child) else { continue }
                if status.st_mode & S_IFMT == S_IFDIR {
                    if child.pathExtension.lowercased() != "app" { folders.append(child) }
                } else if let item = try? entry(at: child) {
                    results.append(item)
                }
            }
        }
        return results
    }

    private func entry(at url: URL) throws -> Entry {
        let name = url.lastPathComponent
        guard name.lowercased().hasPrefix("codex-"), name.lowercased().hasSuffix(".tar.gz") else {
            throw AgentVMError("Choose a Codex CLI archive.")
        }
        let identity = try Identity(url)
        guard identity.file.size > 0, identity.file.size <= GuestCodexReleaseArchive.maximumBytes else {
            throw AgentVMError("The Codex archive has an invalid size.")
        }
        let version = try Self.codexVersion(url)
        guard try Identity(url) == identity else { throw AgentVMError("The installer changed.") }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(identity) + Data(version.utf8) + Data(url.resolvingSymlinksInPath().path.utf8)
        let id = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let item = GuestInstallerItem(id: id, name: name, version: version, bytes: identity.file.size)
        guard item.isValid else { throw AgentVMError("The installer name or version is invalid.") }
        return Entry(item: item, url: url, identity: identity)
    }

    private func copy(_ source: Entry, to destination: URL) throws {
        let identity = source.identity
        guard try Identity(source.url) == identity else {
            throw AgentVMError("This installer changed. Refresh and choose again.")
        }
        try VMBaseStore.copyFile(at: source.url, to: destination, mode: 0o400)
        guard try Identity(source.url) == identity, try VMFileIdentity(of: destination).size == identity.file.size
        else { throw AgentVMError("The installer changed while being copied.") }
    }

    private struct Manifest: Decodable {
        let version: String
        let target: String
        let variant: String
    }

    private static func codexVersion(_ url: URL) throws -> String {
        let listing = try tar(["-tvzf", url.path], limit: GuestCodexReleaseArchive.maximumListingBytes)
        _ = try GuestCodexReleaseArchive.members(listing)
        let data = try tar(["-xOzf", url.path, "codex-package.json"], limit: 16_384)
        guard let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
            manifest.target == "aarch64-apple-darwin", manifest.variant == "codex"
        else { throw AgentVMError("Choose the complete Apple silicon Codex package.") }
        return manifest.version
    }

    private static func tar(_ arguments: [String], limit: Int) throws -> Data {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/tar")
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardOutput = output
        try process.run()
        let input = output.fileHandleForReading
        defer { try? input.close() }
        var data = Data()
        while let chunk = try input.read(upToCount: limit + 1 - data.count), !chunk.isEmpty {
            data.append(chunk)
            if data.count > limit {
                process.terminate()
                throw AgentVMError("The Codex archive metadata is too large.")
            }
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw AgentVMError("Could not read the Codex archive.") }
        return data
    }
}
