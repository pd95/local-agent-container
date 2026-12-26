import Darwin
import Foundation

struct VMInstallerSelection: Codable, Equatable, Sendable {
    let tools: [GuestDeveloperTool: URL]
    let additionalFiles: [URL]
    var onlineTools: Set<GuestDeveloperTool>?
    var xcodeAgreement: VMSetupPlan.Source?

    var requestedOnlineTools: Set<GuestDeveloperTool> { onlineTools ?? [] }
    var selectedTools: Set<GuestDeveloperTool> { Set(tools.keys).union(requestedOnlineTools) }
    var isEmpty: Bool { selectedTools.isEmpty && additionalFiles.isEmpty }
    var needsNetwork: Bool { !requestedOnlineTools.isEmpty }
    var needsOfflineBoot: Bool { tools[.homebrew] != nil }
    var isLocalCLTOnly: Bool {
        tools[.commandLineTools] != nil && requestedOnlineTools.isEmpty && tools.count == 1 && additionalFiles.isEmpty
    }

    func validate(guestMajor: Int, sharedFolders: [VMSharedFolder]) throws {
        guard !isEmpty else { throw AgentVMError("Choose an installer or add a file or folder.") }
        try Self.checkGuestSupport(guestMajor, automated: !selectedTools.isEmpty)
        guard requestedOnlineTools.allSatisfy(\.supportsOnlineInstallation),
            requestedOnlineTools.isDisjoint(with: tools.keys)
        else { throw AgentVMError("Choose one supported installer source for each tool.") }
        try VMSharedFolder.requireInstallerShareNameAvailable(in: sharedFolders)
        for (tool, url) in tools { _ = try tool.installer(at: url) }
        try Self.validateAdditionalFiles(additionalFiles)
    }

    static func checkGuestSupport(_ guestMajor: Int, automated: Bool) throws {
        let minimum = automated ? 15 : VMSharedFolder.minimumGuestMajor
        guard guestMajor >= minimum else {
            let feature = automated ? "Developer Tools" : "Installer file sharing"
            throw AgentVMError("\(feature) requires macOS \(minimum) or later in the VM.")
        }
    }

    static func validateAdditionalFiles(_ files: [URL]) throws {
        var names: Set<String> = []
        for url in files {
            let name = url.lastPathComponent
            guard url.isFileURL, !name.isEmpty, name != ".", name != "..", !name.contains("/"),
                !name.contains(":"), name.rangeOfCharacter(from: .controlCharacters) == nil
            else { throw AgentVMError("Choose files or folders with valid Finder names.") }
            let key = name.precomposedStringWithCanonicalMapping
                .folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
            guard names.insert(key).inserted else { throw AgentVMError("Choose only one item named “\(name)”.") }
            _ = try VMInstallerFolderCopy.sourceStatus(url)
        }
    }
}

struct VMDeveloperToolsRun: Sendable {
    struct MediaIdentity: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
    }

    struct Staged: Sendable {
        let run: VMDeveloperToolsRun
        let identity: MediaIdentity

        func remove() throws { try run.removeMedia(matching: identity) }
    }
    let directory: URL
    let statusFile: URL
    let id: UUID

    init(runtime: VMRuntime, id: UUID) {
        directory = runtime.directory.appending(path: "developer-tools-\(id.uuidString)", directoryHint: .isDirectory)
        statusFile = runtime.directory.appending(path: "developer-tools-status.json")
        self.id = id
    }

    func prepare(
        _ selections: [GuestDeveloperTool: URL], additionalFiles: [URL] = [],
        onlineTools: Set<GuestDeveloperTool> = [], usesSavedAdministrator: Bool = false,
        xcodeAgreement: VMSetupPlan.Source? = nil
    ) throws -> MediaIdentity {
        let files = FileManager.default
        try VMInstallerSelection.validateAdditionalFiles(additionalFiles)
        try files.createDirectory(
            at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let identity = try mediaIdentity()
        do {
            var media: [GuestDeveloperToolsJob.Media] = []
            var agreement: String?
            for tool in GuestDeveloperTool.installationOrder {
                guard let selected = selections[tool] else { continue }
                try Task.checkCancellation()
                let installer = try tool.installer(at: selected)
                let filename = "\(tool.rawValue).\(installer.format)"
                let destination = directory.appending(path: filename)
                try VMBaseStore.copyFile(at: installer.url, to: destination, mode: 0o400)
                let (file, size) = try GuestDeveloperToolsJob.openFile(destination)
                defer { try? file.close() }
                let digest = try GuestDeveloperToolsJob.digest(of: file, bytes: size)
                if tool == .xcode, let xcodeAgreement {
                    guard try VMSetupPlan.Source(selected) == xcodeAgreement else {
                        throw AgentVMError("The Xcode archive changed. Select it again before installing.")
                    }
                    agreement = digest
                }
                media.append(.init(tool: tool, format: installer.format, bytes: size, digest: digest))
            }
            if !additionalFiles.isEmpty { try stageAdditionalFiles(additionalFiles) }
            let job = GuestDeveloperToolsJob(
                id: id, media: media, hasAdditionalFiles: additionalFiles.isEmpty ? nil : true,
                onlineTools: onlineTools.isEmpty ? nil : onlineTools,
                usesSavedAdministrator: usesSavedAdministrator ? true : nil, xcodeAgreement: agreement)
            guard job.isValid else { throw AgentVMError("Choose an installer or add a file or folder.") }
            let request = directory.appending(path: GuestDeveloperToolsJob.filename)
            try JSONEncoder().encode(job).write(to: request, options: .atomic)
            if !job.selectedTools.isEmpty { try write(.init(jobID: id, phase: .waitingForGuest)) }
            return identity
        } catch {
            try? removeMedia(matching: identity)
            throw error
        }
    }

    private func stageAdditionalFiles(_ files: [URL]) throws {
        let folder = directory.appending(path: GuestDeveloperToolsJob.additionalFilesName, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        for url in files {
            try Task.checkCancellation()
            let status = try VMInstallerFolderCopy.sourceStatus(url)
            let destination = folder.appending(path: url.lastPathComponent)
            if status.st_mode & S_IFMT == S_IFDIR {
                try VMInstallerFolderCopy.copy(url, to: destination, identity: status)
                continue
            }
            let original = try VMFileIdentity(of: url)
            try VMBaseStore.copyFile(at: url, to: destination, mode: 0o400)
            _ = try VMFileIdentity(of: destination)
            guard try VMFileIdentity(of: url) == original else {
                throw AgentVMError("“\(url.lastPathComponent)” changed while it was being shared.")
            }
        }
    }

    func write(_ report: GuestDeveloperToolsReport) throws {
        try JSONEncoder().encode(report).write(to: statusFile, options: .atomic)
    }

    func mediaIdentity(at location: URL? = nil) throws -> MediaIdentity {
        let path = location?.path ?? directory.path
        var info = stat()
        guard lstat(path, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFDIR,
            info.st_mode & 0o077 == 0
        else { throw AgentVMError("Could not verify the private Developer Tools media folder.") }
        return MediaIdentity(device: info.st_dev, inode: info.st_ino)
    }

    func removeMedia(matching expected: MediaIdentity) throws {
        guard try mediaIdentity() == expected else {
            throw AgentVMError("The staged Developer Tools media folder changed.")
        }
        let retired = directory.deletingLastPathComponent().appending(path: ".retired-tools-\(UUID().uuidString)")
        guard renamex_np(directory.path, retired.path, UInt32(RENAME_EXCL)) == 0,
            try mediaIdentity(at: retired) == expected
        else { throw AgentVMError("Could not retire the staged Developer Tools media.") }
        try FileManager.default.removeItem(at: retired)
    }

    static func readStatus(in runtime: VMRuntime) -> GuestDeveloperToolsReport? {
        guard let report = readPersistedStatus(in: runtime) else { return nil }
        if !report.phase.isFinished, runtime.status()?.id != report.jobID {
            var interrupted = report
            interrupted.phase = .interrupted
            return interrupted
        }
        return report
    }

    static func readPersistedStatus(in runtime: VMRuntime) -> GuestDeveloperToolsReport? {
        let location = runtime.directory.appending(path: "developer-tools-status.json")
        guard let (file, size) = try? GuestDeveloperToolsJob.openFile(location) else { return nil }
        defer { try? file.close() }
        var info = stat()
        guard fstat(file.fileDescriptor, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0,
            size <= 4096, let data = try? file.read(upToCount: 4097), data.count <= 4096,
            let report = try? JSONDecoder().decode(GuestDeveloperToolsReport.self, from: data), report.isValid
        else { return nil }
        return report
    }
}
