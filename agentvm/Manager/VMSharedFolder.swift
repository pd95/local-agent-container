import Darwin
import Foundation
import Virtualization

struct VMSharedFolder: Codable, Equatable, Identifiable, Sendable {
    static let setupName = GuestSharedFiles.setupName
    static let minimumGuestMajor = 13

    static func supported(in release: String) -> Bool {
        (GuestMacOSVersion(release)?.major ?? 0) >= minimumGuestMajor
    }

    let id: UUID
    let path: String
    let bookmark: Data
    var name: String
    var readOnly: Bool
    var workspace: Bool?

    var project: GuestWorkspace.Project? {
        workspace == true ? .init(id: id, name: name) : nil
    }

    var mountName: String { project?.mountName ?? name }

    init(directory: URL, name: String? = nil, readOnly: Bool = true, id: UUID = UUID()) throws {
        guard directory.isFileURL, let physical = Self.physicalDirectory(directory) else {
            throw AgentVMError("Choose an available folder on this Mac.")
        }
        self.id = id
        path = physical.path
        self.name = name ?? physical.lastPathComponent
        self.readOnly = readOnly
        try Self.checkAccess(to: physical, readOnly: readOnly)
        bookmark = try physical.bookmarkData()
    }

    func resolve(readOnly override: Bool? = nil) throws -> URL {
        var stale = false
        let location = try? URL(
            resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting], bookmarkDataIsStale: &stale)
        guard let location, location.isFileURL, !stale, let saved = Self.physicalDirectory(location), saved.path == path
        else { throw AgentVMError("“\(name)” moved or is unavailable. Choose its Mac folder again.") }
        try Self.checkAccess(to: saved, readOnly: override ?? readOnly)
        return saved
    }

    static func validateNames(_ folders: [Self], reserveInstallers: Bool = true) throws {
        try requireCodexNamesAvailable(in: folders)
        if reserveInstallers { try requireInstallerShareNameAvailable(in: folders) }
        var names = Set([setupName, GuestSSHBootstrapRequest.shareName].map(nameKey))
        guard folders.compactMap(\.project).count <= GuestWorkspace.limit else {
            throw AgentVMError("Use at most \(GuestWorkspace.limit) workspace projects per VM.")
        }
        var paths: Set<String> = []
        var ids: Set<UUID> = []
        var mounts: Set<String> = []
        for folder in folders {
            let name = folder.name
            guard folder.project?.valid != false, mounts.insert(nameKey(folder.mountName)).inserted else {
                throw AgentVMError("Choose another project name for “\(folder.path)”.")
            }
            guard !name.isEmpty, name == name.trimmingCharacters(in: .whitespacesAndNewlines),
                name != ".", name != "..", name.rangeOfCharacter(from: .controlCharacters) == nil,
                !name.contains("/"), !name.contains(":"),
                (try? VZMultipleDirectoryShare.validateName(name)) != nil
            else { throw AgentVMError("Enter a valid guest name for “\(folder.path)”.") }
            guard names.insert(nameKey(name)).inserted else {
                throw AgentVMError("“\(name)” is already used or reserved. Choose another guest name.")
            }
            guard paths.insert(folder.path).inserted, ids.insert(folder.id).inserted else {
                throw AgentVMError("Each Mac folder can be shared once per VM.")
            }
        }
    }

    static func requireInstallerShareNameAvailable(in folders: [Self]) throws {
        let reserved = nameKey(GuestDeveloperToolsJob.shareName)
        if let conflict = folders.first(where: { nameKey($0.name) == reserved }) {
            throw AgentVMError("Choose another guest name for “\(conflict.name)”. AgentVM Installers is reserved.")
        }
    }

    static func resolveAll(_ folders: [Self], reserveInstallers: Bool = true) throws -> [(folder: Self, url: URL)] {
        try validateNames(folders, reserveInstallers: reserveInstallers)
        return try folders.map { ($0, try $0.resolve()) }
    }

    static func validated(_ folders: [Self], supported: Bool, library: VMLibrary) throws -> [Self]? {
        guard !folders.isEmpty else { return nil }
        guard supported else { throw AgentVMError("Shared folders require a macOS 13 or later guest.") }
        _ = try resolveAll(folders)
        for folder in folders where folder.project != nil {
            try folder.validateProject(in: library, alongside: folders.filter { $0.id != folder.id })
        }
        return folders
    }

    static func nameError(in folders: [Self]) -> String? {
        do {
            try validateNames(folders)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private static func requireCodexNamesAvailable(in folders: [Self]) throws {
        let reserved = GuestCodexMigration.shareNames.map(nameKey)
        if let conflict = folders.first(where: { folder in
            let key = nameKey(folder.name)
            return reserved.contains { key == $0 || key.hasPrefix($0 + " ") }
        }) {
            throw AgentVMError("“\(conflict.name)” is reserved for Codex migration. Choose another guest name.")
        }
    }

    private static func nameKey(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
    }

    static func physicalDirectory(_ folder: URL) -> URL? {
        guard let path = realpath(folder.path, nil) else { return nil }
        defer { free(path) }
        return URL(filePath: String(cString: path), directoryHint: .isDirectory)
    }

    func containsLibrary(_ library: VMLibrary) -> Bool {
        let root = Self.physicalDirectory(library.root) ?? library.root.resolvingSymlinksInPath()
        return root.pathComponents.starts(with: URL(filePath: path, directoryHint: .isDirectory).pathComponents)
    }

    private static func checkAccess(to folder: URL, readOnly: Bool) throws {
        let files = FileManager.default
        guard (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
            files.isReadableFile(atPath: folder.path), files.isExecutableFile(atPath: folder.path)
        else { throw AgentVMError("The Mac folder “\(folder.path)” is unavailable or unreadable.") }
        guard readOnly || files.isWritableFile(atPath: folder.path) else {
            throw AgentVMError("The Mac folder “\(folder.path)” is read-only. Change its access to Read Only.")
        }
    }
}
