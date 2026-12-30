import CryptoKit
import Darwin
import Foundation

struct GuestXcodeBuild: Codable, Equatable, Sendable {
    let version: String
    let build: String
    let codeHash: String

    var isValid: Bool {
        GuestDetails.isVersionText(version) && GuestDetails.isVersionText(build)
            && codeHash.utf8.count == 40
            && codeHash.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

enum GuestXcodeSetup {
    static let executablePath = "Contents/Developer/usr/bin/xcodebuild"
    private static let unsafeCopy = GuestDeveloperToolsError("Check the ownership of Xcode.app in Applications.")

    // APFS clones can retain the extracting user's ownership on individual files.
    // Only the root worker's private, freshly copied tree may be changed.
    static func protectCopy(_ app: URL) throws {
        try checkEntry(app, directory: true, protect: true)
        var traversalFailed = false
        guard
            let entries = FileManager.default.enumerator(
                at: app, includingPropertiesForKeys: nil,
                errorHandler: { _, _ in
                    traversalFailed = true
                    return false
                })
        else { throw unsafeCopy }
        while let entry = entries.nextObject() as? URL {
            try checkEntry(entry, protect: true)
        }
        guard !traversalFailed else { throw unsafeCopy }
        try verifyExecutablePath(app)
    }

    static func place(_ protected: URL, at destination: URL, authorize: () throws -> Void) throws {
        try verifyExecutablePath(protected)
        try authorize()
        guard renamex_np(protected.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw GuestDeveloperToolsError("Could not place Xcode in Applications without replacing another copy.")
        }
    }

    static func verifyExecutablePath(_ app: URL) throws {
        var path = app
        try checkEntry(path, directory: true)
        for component in executablePath.split(separator: "/") {
            path.append(path: String(component))
            try checkEntry(path, directory: component != "xcodebuild")
        }
    }

    private static func checkEntry(_ path: URL, directory: Bool? = nil, protect: Bool = false) throws {
        var info = stat()
        guard lstat(path.path, &info) == 0 else { throw unsafeCopy }
        let type = info.st_mode & S_IFMT
        if let directory, type != (directory ? S_IFDIR : S_IFREG) { throw unsafeCopy }
        guard type == S_IFDIR || (info.st_nlink == 1 && (type == S_IFLNK || type == S_IFREG))
        else { throw GuestDeveloperToolsError("Xcode contains a hard link or unsupported file type.") }
        guard type == S_IFLNK || info.st_mode & 0o6000 == 0 else {
            throw GuestDeveloperToolsError("Xcode contains an executable with elevated permissions.")
        }
        if protect, info.st_uid != geteuid() {
            guard geteuid() == 0, lchown(path.path, 0, 0) == 0, lstat(path.path, &info) == 0
            else { throw GuestDeveloperToolsError("Could not secure ownership of the private Xcode copy.") }
        }
        guard info.st_uid == geteuid() else { throw unsafeCopy }
        if type != S_IFLNK {
            if protect, info.st_mode & 0o022 != 0 {
                guard chmod(path.path, info.st_mode & 0o755) == 0, lstat(path.path, &info) == 0
                else { throw GuestDeveloperToolsError("Could not secure the private Xcode copy’s write permissions.") }
            }
            guard info.st_mode & 0o022 == 0 else { throw unsafeCopy }
            if try hasAccessList(path) {
                guard protect, let empty = acl_init(1) else { throw unsafeCopy }
                defer { acl_free(UnsafeMutableRawPointer(empty)) }
                guard acl_set_link_np(path.path, ACL_TYPE_EXTENDED, empty) == 0, try !hasAccessList(path)
                else { throw GuestDeveloperToolsError("Could not secure the private Xcode copy’s access list.") }
            }
        }
    }

    private static func hasAccessList(_ path: URL) throws -> Bool {
        if let acl = acl_get_link_np(path.path, ACL_TYPE_EXTENDED) {
            acl_free(UnsafeMutableRawPointer(acl))
            return true
        }
        guard errno == ENOENT else { throw GuestDeveloperToolsError("Could not inspect Xcode access permissions.") }
        return false
    }

    enum Step: String, Codable, Sendable {
        case checking, agreement, components, verifying

        var title: String {
            switch self {
            case .checking: "Verifying the signed Xcode build…"
            case .agreement: "Accepting the Xcode agreement…"
            case .components: "Installing required Xcode components…"
            case .verifying: "Verifying Xcode first launch…"
            }
        }
    }

    static func complete(
        _ build: GuestXcodeBuild, verify: () throws -> GuestXcodeBuild,
        progress: (Step) throws -> Void, authorize: () throws -> Void = {},
        runtimeVersion: () throws -> String, run: ([String]) throws -> Void
    ) throws {
        guard build.isValid, try verify() == build else {
            throw GuestDeveloperToolsError("Xcode changed. Check the installed build before continuing.")
        }
        // Let macOS finish its first execution checks on a read-only command before accepting the agreement.
        try authorize()
        let lines = try runtimeVersion().split(whereSeparator: \.isNewline)
        guard lines == ["Xcode \(build.version)", "Build version \(build.build)"] else {
            throw GuestDeveloperToolsError("xcodebuild reported a different version or build. Check Xcode in Guest.")
        }
        try progress(.agreement)
        try authorize()
        do {
            try run(["-license", "accept"])
        } catch {
            throw GuestDeveloperToolsError("Could not accept the Xcode agreement. \(error.localizedDescription)")
        }
        guard try verify() == build else {
            throw GuestDeveloperToolsError("Xcode changed. Check the installed build before continuing.")
        }
        try progress(.components)
        try authorize()
        do {
            try run(["-runFirstLaunch"])
        } catch {
            throw GuestDeveloperToolsError("Xcode components could not finish. \(error.localizedDescription)")
        }
        try progress(.verifying)
    }
}

struct GuestDeveloperToolsJob: Codable, Equatable, Sendable {
    struct Media: Codable, Equatable, Sendable {
        let tool: GuestDeveloperTool
        let format: String
        let bytes: Int64
        let digest: String

        var fileName: String { "\(tool.rawValue).\(format)" }

        var isValid: Bool {
            tool.extensions.contains(format) && bytes > 0 && GuestDeveloperToolsJob.isDigest(digest)
        }
    }

    static let shareName = "AgentVM Installers"
    static let additionalFilesName = "Additional Files"
    static let filename = ".request.json"
    static let maximumRequestBytes = 2048
    static let guestVolume = URL(filePath: "/Volumes/My Shared Files", directoryHint: .isDirectory)
    static let guestShare = guestVolume.appending(path: shareName, directoryHint: .isDirectory)

    let id: UUID
    let media: [Media]
    var hasAdditionalFiles: Bool?
    var onlineTools: Set<GuestDeveloperTool>?
    var usesSavedAdministrator: Bool?
    var xcodeAgreement: String?
    var resumeXcode: GuestXcodeBuild?
    var onlineJobID: UUID?
    var nativeSession: GuestShutdown.Session?

    var includesHomebrew: Bool { media.contains { $0.tool == .homebrew } }
    var administratorMedia: [Media] { media.filter { $0.tool != .codex } }
    var requestedOnlineTools: Set<GuestDeveloperTool> { onlineTools ?? [] }
    var selectedTools: Set<GuestDeveloperTool> {
        let tools = Set(media.map(\.tool)).union(requestedOnlineTools)
        return resumeXcode == nil ? tools : tools.union([.xcode])
    }
    var needsAdministrator: Bool { !administratorMedia.isEmpty || resumeXcode != nil }
    var needsNetwork: Bool { !requestedOnlineTools.isEmpty }

    var isValid: Bool {
        if let nativeSession {
            guard nativeSession.user != 0, needsAdministrator, onlineJobID == nil else { return false }
        }
        if onlineJobID != nil {
            return media.isEmpty && requestedOnlineTools.count == 1
                && requestedOnlineTools.allSatisfy(\.supportsOnlineInstallation)
                && hasAdditionalFiles != true && usesSavedAdministrator != true
                && xcodeAgreement == nil && resumeXcode == nil
        }
        if let resumeXcode {
            return resumeXcode.isValid && xcodeAgreement == nil && media.isEmpty && requestedOnlineTools.isEmpty
                && hasAdditionalFiles != true && usesSavedAdministrator != true
        }
        if let xcodeAgreement, !media.contains(where: { $0.tool == .xcode && $0.digest == xcodeAgreement }) {
            return false
        }
        guard requestedOnlineTools.isEmpty, usesSavedAdministrator != true else { return false }
        if hasAdditionalFiles == true { return media.isEmpty }
        return media.count == 1 && media.allSatisfy(\.isValid) && media.first?.tool != .codex
    }

    var isAdditionalFilesOnly: Bool {
        isValid && hasAdditionalFiles == true && selectedTools.isEmpty && resumeXcode == nil
    }

    static func read(from directory: URL, id: UUID) throws -> (job: Self, digest: String) {
        let request = try readManifest(from: directory)
        guard request.job.id == id else {
            throw GuestDeveloperToolsError("The Developer Tools request does not match this VM boot.")
        }
        return request
    }

    func matchesOnline(job: UUID, tool: GuestDeveloperTool) -> Bool {
        isValid && onlineJobID == job && requestedOnlineTools == [tool]
    }

    static func additionalFilesDirectory(in share: URL) -> URL? {
        guard (try? readManifest(from: share).job.isAdditionalFilesOnly) == true else { return nil }
        let directory = share.appending(path: additionalFilesName, directoryHint: .isDirectory)
        var info = stat()
        return lstat(directory.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR ? directory : nil
    }

    static func mountedAdditionalFilesDirectory() -> URL? {
        guard (try? verifyInstallerMount(at: guestShare)) != nil,
            let directory = additionalFilesDirectory(in: guestShare), (try? verifyInstallerMount(at: directory)) != nil
        else { return nil }
        return directory
    }

    static func verifyInstallerMount(at directory: URL) throws {
        var volume = statfs()
        var folder = statfs()
        var info = stat()
        guard statfs(guestVolume.path, &volume) == 0,
            statfs(directory.path, &folder) == 0, lstat(directory.path, &info) == 0,
            info.st_mode & S_IFMT == S_IFDIR, memcmp(&volume.f_fsid, &folder.f_fsid, MemoryLayout<fsid_t>.size) == 0
        else { throw GuestDeveloperToolsError("The installer is not on the AgentVM VirtioFS share.") }
        let type = mountText(volume.f_fstypename)
        let mount = mountText(volume.f_mntonname)
        guard type == "AppleVirtIOFS", mount == guestVolume.path else {
            throw GuestDeveloperToolsError("Unexpected installer mount (\(type) at \(mount)).")
        }
    }

    private static func mountText<Value>(_ bytes: Value) -> String {
        withUnsafeBytes(of: bytes) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    private static func readManifest(from directory: URL) throws -> (job: Self, digest: String) {
        let url = directory.appending(path: filename)
        let (file, size) = try openFile(url)
        defer { try? file.close() }
        guard size <= Int64(maximumRequestBytes), let data = try file.read(upToCount: maximumRequestBytes + 1),
            data.count <= maximumRequestBytes, let job = try? JSONDecoder().decode(Self.self, from: data),
            job.isValid
        else { throw GuestDeveloperToolsError("The Developer Tools request does not match this VM boot.") }
        return (job, hex(SHA256.hash(data: data)))
    }

    static func openFile(_ url: URL) throws -> (file: FileHandle, size: Int64) {
        let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { throw GuestDeveloperToolsError("Could not open \(url.lastPathComponent).") }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 else {
            close(descriptor)
            throw GuestDeveloperToolsError("Choose a regular, nonempty installer file.")
        }
        return (FileHandle(fileDescriptor: descriptor, closeOnDealloc: true), info.st_size)
    }

    static func digest(of file: FileHandle, bytes expected: Int64) throws -> String {
        var digest = SHA256()
        var remaining = expected
        while let data = try file.read(upToCount: 4 * 1024 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            remaining -= Int64(data.count)
            guard remaining >= 0 else { throw GuestDeveloperToolsError("The installer size changed.") }
            digest.update(data: data)
        }
        guard remaining == 0 else { throw GuestDeveloperToolsError("The installer size changed.") }
        return hex(digest.finalize())
    }

    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    static func isDigest(_ digest: String) -> Bool {
        digest.utf8.count == 64 && digest.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

struct GuestDeveloperToolsReport: Codable, Equatable, Sendable {
    enum Phase: String, Codable, Sendable {
        case waitingForGuest, approval, installing, complete, cancelled, failed, interrupted

        var isFinished: Bool { self == .complete || self == .cancelled || self == .failed || self == .interrupted }
    }

    struct Result: Codable, Equatable, Sendable {
        let tool: GuestDeveloperTool
        var version: String?
        var build: String?
        var needsFirstLaunch: Bool?
        var failure: String?
        var xcodeBuild: GuestXcodeBuild?
        var freshHomebrewPackage: String?

        var isValid: Bool {
            (version.map(GuestDetails.isVersionText) ?? (failure != nil))
                && (build.map(GuestDetails.isVersionText) ?? true)
                && (needsFirstLaunch != true || tool == .xcode)
                && (freshHomebrewPackage == nil || (tool == .homebrew && freshHomebrewPackage == version))
                && (xcodeBuild.map {
                    tool == .xcode && $0.isValid && $0.version == version && $0.build == build
                } ?? true)
                && (failure.map(GuestDeveloperToolsReport.validMessage) ?? true)
        }
    }

    let jobID: UUID
    var phase: Phase
    var currentTool: GuestDeveloperTool?
    var currentToolIsOnline: Bool?
    var xcodeStep: GuestXcodeSetup.Step?
    var results: [Result] = []
    var message: String?
    var hasVerifiedResults: Bool?

    var isValid: Bool {
        results.count <= GuestDeveloperTool.allCases.count && Set(results.map(\.tool)).count == results.count
            && results.allSatisfy(\.isValid) && (message.map(Self.validMessage) ?? true)
    }

    private static func validMessage(_ text: String) -> Bool {
        text.utf8.count <= 256 && text.rangeOfCharacter(from: .controlCharacters) == nil
    }
}
