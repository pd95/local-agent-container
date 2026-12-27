import CryptoKit
import Darwin
import Foundation

struct VMInstallerLibrary: Sendable {
    let library: VMLibrary

    var directory: URL { library.root.appending(path: "Software", directoryHint: .isDirectory) }
    var managedState: URL { library.root.appending(path: ".installer-state", directoryHint: .isDirectory) }
    var storageLock: URL { library.root.appending(path: ".installer-storage.lock") }

    func prepareManagedState() throws {
        try prepare()
        try FileManager.default.createDirectory(
            at: managedState, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try library.requireOwnedDirectory(managedState)
    }

    func receiptFile(_ id: String) -> URL { managedState.appending(path: "\(id).json") }

    func existing(_ offer: GuestCodexOffer) throws -> GuestInstallerItem? {
        let candidates = try entries().filter {
            $0.item.kind == .codex && $0.item.version == offer.version && $0.item.bytes == offer.bytes
        }
        for entry in candidates {
            if try Self.matches(entry.url, offer: offer) { return entry.item }
        }
        return nil
    }

    private static func matches(_ file: URL, offer: GuestCodexOffer) throws -> Bool {
        let (handle, bytes) = try GuestDeveloperToolsJob.openFile(file)
        defer { try? handle.close() }
        guard bytes == offer.bytes else { return false }
        return try GuestDeveloperToolsJob.digest(of: handle, bytes: bytes) == offer.digest
    }

    func importDownload(_ file: URL, offer: GuestCodexOffer) throws -> GuestInstallerItem {
        guard offer.isValid, file.lastPathComponent == GuestCodexReleaseArchive.filename,
            try Self.matches(file, offer: offer), try entry(at: file).item.version == offer.version
        else { throw AgentVMError("The downloaded Codex package did not match the selected release.") }
        try Task.checkCancellation()
        if let existing = try existing(offer) { return existing }
        let item = try importInstaller(file, download: offer)
        do {
            try applyAutomaticRetention(for: item)
        } catch {
            NSLog("Could not apply installer retention: %@", error.localizedDescription)
        }
        return item
    }

    func managedOffer(for item: GuestInstallerItem) -> GuestCodexOffer? {
        guard let entry = try? entries().first(where: { $0.item == item }) else { return nil }
        return managedOffer(for: entry)
    }

    func managedOffer(for entry: Entry) -> GuestCodexOffer? {
        let item = entry.item
        guard item.isValid, item.kind == .codex,
            let offer = try? library.read(GuestCodexOffer.self, from: receiptFile(item.id)),
            offer.isValid, offer.version == item.version, offer.bytes == item.bytes,
            (try? Self.matches(entry.url, offer: offer)) == true
        else { return nil }
        return offer
    }

    func prepare() throws {
        try library.prepareRoot()
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try library.requireOwnedDirectory(directory)
    }

    func catalog() throws -> [GuestInstallerItem] {
        try entries().map(\.item).sorted(by: GuestInstallerItem.precedes)
    }

    static func latestCodex(in items: [GuestInstallerItem]) -> GuestInstallerItem? {
        let candidates = items.filter {
            $0.kind == .codex && $0.isValid && $0.version.map(GuestInstallerItem.isVersion) == true
        }.sorted(by: GuestInstallerItem.precedes)
        guard let first = candidates.first, candidates.filter({ $0.version == first.version }).count == 1 else {
            return nil
        }
        return first
    }

    func importInstaller(
        _ source: URL, tool: GuestDeveloperTool? = nil, download: GuestCodexOffer? = nil
    ) throws -> GuestInstallerItem {
        try prepareManagedState()
        let original = try entry(at: source, tool: tool)
        let name = try libraryName(for: original, tool: tool)
        let product = directory.appending(path: original.item.product, directoryHint: .isDirectory)
        let folder = product.appending(path: original.item.version ?? "Unversioned", directoryHint: .isDirectory)
        for path in [product, folder] {
            try FileManager.default.createDirectory(
                at: path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try library.requireOwnedDirectory(path)
        }
        let temporary = folder.appending(path: ".import-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try copy(original, to: temporary)
        let lock = try VMFileLock(at: storageLock, wait: true)
        defer { lock.release() }
        let destination = folder.appending(path: name)
        if renamex_np(temporary.path, destination.path, UInt32(RENAME_EXCL)) == 0 {
            return try recordImport(destination, kind: original.item.kind, download: download)
        }
        guard errno == EEXIST else { throw AgentVMError("Could not publish the installer.") }
        let unique = folder.appending(path: "\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: unique, withIntermediateDirectories: false)
        let alternate = unique.appending(path: name)
        guard renamex_np(temporary.path, alternate.path, UInt32(RENAME_EXCL)) == 0 else {
            throw AgentVMError("Could not publish the installer.")
        }
        return try recordImport(alternate, kind: original.item.kind, download: download)
    }

    // The library also supports Finder imports. Preserve the selected product across rescans.
    private func libraryName(for original: Entry, tool: GuestDeveloperTool?) throws -> String {
        let name = original.item.name
        guard let tool, try Self.kind(of: original.url) != original.item.kind else { return name }
        let prefix =
            switch tool {
            case .commandLineTools: "Command_Line_Tools"
            case .homebrew: "Homebrew"
            case .xcode: "Xcode"
            case .codex: "codex"
            }
        let result = "\(prefix)-\(name)"
        guard result.utf8.count <= 255 else { throw AgentVMError("Shorten the installer filename and try again.") }
        return result
    }

    private func recordImport(
        _ file: URL, kind: GuestInstallerItem.Kind, download: GuestCodexOffer?
    ) throws -> GuestInstallerItem {
        let item = try entry(at: file).item
        guard item.kind == kind else {
            throw AgentVMError("The imported installer does not match the selected product.")
        }
        if let download {
            try library.write(download, to: receiptFile(item.id))
        } else {
            try library.write(item, to: manualReceiptFile(item.id))
        }
        return item
    }

    func stage(
        _ id: String, at destination: URL, request: UUID? = nil, xcodeAgreement: String? = nil,
        nativeSession: GuestShutdown.Session? = nil, expectedName: String? = nil
    ) throws -> GuestInstallerWire.Media {
        let available = try entries()
        guard GuestDeveloperToolsJob.isDigest(id), let selected = available.first(where: { $0.item.id == id })
        else {
            if let expectedName {
                if available.contains(where: { $0.item.name == expectedName }) {
                    throw GuestInstallerWire.Progress.MediaFailure.changed
                }
                throw GuestInstallerWire.Progress.MediaFailure.unavailable
            }
            throw AgentVMError("This installer changed or disappeared. Refresh and choose again.")
        }
        let item = selected.item
        guard xcodeAgreement == nil || (item.kind == .xcode && xcodeAgreement == item.id && request != nil) else {
            throw AgentVMError("Choose the Xcode archive again before accepting its agreement.")
        }
        let format = item.kind == .codex ? "tar.gz" : selected.url.pathExtension.lowercased()
        let name = item.kind.tool.map { "\($0.rawValue).\(format)" } ?? item.name
        let file = destination.appending(path: name)
        try copy(selected, to: file)
        if item.kind == .app {
            let tree = try GuestInstallerTree(file)
            guard tree == selected.tree else { throw AgentVMError("The selected application changed.") }
            return .init(item: item, digest: tree.digest, fileName: name)
        }
        let (input, bytes) = try GuestDeveloperToolsJob.openFile(file)
        defer { try? input.close() }
        let digest = try GuestDeveloperToolsJob.digest(of: input, bytes: bytes)
        let agreement = xcodeAgreement == nil ? nil : digest
        if let tool = item.kind.tool, tool != .codex, let request {
            let media = GuestDeveloperToolsJob.Media(tool: tool, format: format, bytes: bytes, digest: digest)
            let job = GuestDeveloperToolsJob(
                id: request, media: [media], xcodeAgreement: agreement, nativeSession: nativeSession)
            guard job.isValid else { throw AgentVMError("This installer format is unavailable.") }
            try library.write(job, to: destination.appending(path: GuestDeveloperToolsJob.filename))
        }
        return .init(item: item, digest: digest, fileName: name, xcodeAgreement: agreement)
    }

    struct Entry {
        let item: GuestInstallerItem
        let url: URL
        let identity: Identity
        let tree: GuestInstallerTree?
    }

    struct Identity: Encodable, Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let size: Int64
        let modified: Int
        let modifiedNanoseconds: Int
        let changed: Int
        let nanoseconds: Int

        init(_ url: URL) throws {
            let info = try VMInstallerFolderCopy.sourceStatus(url)
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            modified = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
            changed = info.st_ctimespec.tv_sec
            nanoseconds = info.st_ctimespec.tv_nsec
        }
    }

    func entries() throws -> [Entry] {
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
                if status.st_mode & S_IFMT == S_IFDIR && child.pathExtension.lowercased() != "app" {
                    folders.append(child)
                } else if let item = try? entry(at: child) {
                    results.append(item)
                }
            }
        }
        return results
    }

    func entry(at url: URL, tool: GuestDeveloperTool? = nil) throws -> Entry {
        let name = url.lastPathComponent
        let kind: GuestInstallerItem.Kind
        if let tool, let selected = GuestInstallerItem.Kind(rawValue: tool.rawValue) {
            let installer = try tool.installer(at: url)
            try Self.checkContainer(installer)
            kind = selected
        } else {
            kind = try Self.kind(of: url)
        }
        let identity = try Identity(url)
        guard identity.size > 0, kind != .codex || identity.size <= GuestCodexReleaseArchive.maximumBytes else {
            throw AgentVMError("The Codex archive has an invalid size.")
        }
        var version: String?
        var bundleID: String?
        var tree: GuestInstallerTree?
        if kind == .codex {
            version = try Self.codexVersion(url)
        } else if kind == .app {
            guard let info = GuestToolInstallation.boundedPlist(at: url.appending(path: "Contents/Info.plist")),
                info["CFBundleIdentifier"] is String, let executable = info["CFBundleExecutable"] as? String,
                !executable.contains("/"), !executable.hasPrefix("."),
                FileManager.default.isExecutableFile(atPath: url.appending(path: "Contents/MacOS/\(executable)").path)
            else { throw AgentVMError("Choose a complete application bundle.") }
            tree = try GuestInstallerTree(url)
            bundleID = info["CFBundleIdentifier"] as? String
            version = (info["CFBundleShortVersionString"] as? String).flatMap {
                GuestDetails.isVersionText($0) ? $0 : nil
            }
        }
        guard try Identity(url) == identity else { throw AgentVMError("The installer changed.") }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data =
            try encoder.encode(identity) + Data((version ?? "").utf8)
            + Data((tree?.digest ?? "").utf8) + Data(url.resolvingSymlinksInPath().path.utf8)
        let id = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let item = GuestInstallerItem(
            id: id, name: name, version: version, bytes: tree?.bytes ?? identity.size, kind: kind, bundleID: bundleID)
        guard item.isValid else { throw AgentVMError("The installer name or version is invalid.") }
        return Entry(item: item, url: url, identity: identity, tree: tree)
    }

    private static func checkContainer(_ installer: GuestDeveloperTool.Installer) throws {
        // Check the container here. The Guest still verifies the product, signature and installed result.
        let magic: String
        switch installer.format {
        case "pkg", "xip": magic = "xar!"
        case "aea": magic = "AEA1"
        case "dmg": magic = "koly"
        default: return
        }
        let (file, bytes) = try GuestDeveloperToolsJob.openFile(installer.url)
        defer { try? file.close() }
        if installer.format == "dmg" {
            guard bytes >= 512 else { throw AgentVMError("Choose a complete disk image.") }
            try file.seek(toOffset: UInt64(bytes - 512))
        }
        guard try file.read(upToCount: 4) == Data(magic.utf8) else {
            throw AgentVMError("The selected file is not a valid .\(installer.format) installer.")
        }
    }

    private static func kind(of url: URL) throws -> GuestInstallerItem.Kind {
        let name = url.lastPathComponent.lowercased()
        let ext = url.pathExtension.lowercased()
        let status = try VMInstallerFolderCopy.sourceStatus(url)
        if status.st_mode & S_IFMT == S_IFDIR, ext == "app" { return .app }
        guard status.st_mode & S_IFMT == S_IFREG, ext != "ipsw", ext != "app" else {
            throw AgentVMError("Choose a supported installer or a file for manual installation.")
        }
        if name.hasPrefix("codex-"), name.hasSuffix(".tar.gz") { return .codex }
        if name.hasPrefix("xcode"), GuestDeveloperTool.xcode.extensions.contains(ext) { return .xcode }
        if name.hasPrefix("command_line_tools"), ["pkg", "dmg"].contains(ext) { return .commandLineTools }
        if name.hasPrefix("homebrew"), ext == "pkg" { return .homebrew }
        if ["zip", "dmg", "pkg"].contains(ext), let kind = GuestInstallerItem.Kind(rawValue: ext) { return kind }
        return .manual
    }

    private func copy(_ source: Entry, to destination: URL) throws {
        let identity = source.identity
        guard try Identity(source.url) == identity else {
            throw AgentVMError("This installer changed. Refresh and choose again.")
        }
        if let tree = source.tree {
            let status = try VMInstallerFolderCopy.sourceStatus(source.url)
            try VMInstallerFolderCopy.copy(source.url, to: destination, identity: status)
            guard try GuestInstallerTree(destination) == tree else { throw AgentVMError("The application changed.") }
            return
        }
        try VMBaseStore.copyFile(at: source.url, to: destination, mode: 0o400)
        guard try Identity(source.url) == identity, try VMFileIdentity(of: destination).size == identity.size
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
