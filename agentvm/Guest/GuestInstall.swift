import AppKit
import Darwin
import Security
import ServiceManagement

@MainActor
enum GuestInstall {
    struct Installation: Equatable {
        let device: dev_t
        let inode: ino_t
        let signingIdentity: Data
    }

    static let updateCompletedArgument = "--guest-update-completed"
    static let showSetupArgument = "--guest-show-setup"

    private static let applications = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: "Applications", directoryHint: .isDirectory)
    private static let destination = applications.appending(path: "AgentVM-Guest.app", directoryHint: .isDirectory)

    static var isInstalled: Bool {
        Bundle.main.bundleURL.standardizedFileURL.path == destination.standardizedFileURL.path
    }

    private static var isFromSetupShare: Bool {
        let source = Bundle.main.bundleURL.standardizedFileURL
        guard source.path == GuestDeveloperToolsWorker.mountedApp.standardizedFileURL.path else { return false }
        return isMounted(source)
    }

    private nonisolated static func isMounted(_ source: URL) -> Bool {
        return (try? GuestDeveloperToolsJob.verifyInstallerMount(at: source.deletingLastPathComponent())) != nil
            && (try? GuestDeveloperToolsJob.verifyInstallerMount(at: source)) != nil
    }

    static func mountedBuild() async -> GuestBuild? {
        let source = GuestDeveloperToolsWorker.mountedApp
        return await Task.detached(priority: .utility) {
            guard isMounted(source) else { return nil }
            return build(at: source)
        }.value
    }

    static func reviewMountedBuild(_ expected: GuestBuild) async throws {
        guard await mountedBuild() == expected else {
            throw GuestInstallError("The build in AgentVM Setup changed. Open it in Finder to compare again.")
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.allowsRunningApplicationSubstitution = false
        configuration.createsNewApplicationInstance = true
        _ = try await NSWorkspace.shared.openApplication(
            at: GuestDeveloperToolsWorker.mountedApp, configuration: configuration)
    }

    static let builds: GuestBuildComparison = {
        let opened = build(at: Bundle.main.bundleURL)
        let hasInstallation = FileManager.default.fileExists(atPath: destination.path)
        return GuestBuildComparison(
            opened: opened, installed: isInstalled ? opened : build(at: destination),
            hasInstallation: hasInstallation, isFromSetupShare: isFromSetupShare)
    }()

    static func openInstalled() async throws {
        try requireOwnedDirectory(applications)
        let lock = try installLock()
        defer { close(lock) }
        try requireOwnedDirectory(destination)
        _ = try signingIdentity(at: destination)
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.allowsRunningApplicationSubstitution = false
        if runningCopies.isEmpty {
            configuration.arguments = [showSetupArgument]
            configuration.createsNewApplicationInstance = true
        }
        _ = try await NSWorkspace.shared.openApplication(at: destination, configuration: configuration)
    }

    static func runningInstallation() -> Installation? {
        guard isInstalled, let installation = try? installedBundle(), installation.signingIdentity.count == 20 else {
            return nil
        }
        let hash = installation.signingIdentity.map { String(format: "%02x", $0) }.joined()
        let expression = "identifier \"local.agentctl.AgentVM.Guest\" and cdhash H\"\(hash)\""
        var code: SecCode?
        var requirement: SecRequirement?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
            SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess,
            let requirement, SecCodeCheckValidity(code, [], requirement) == errSecSuccess
        else { return nil }
        return installation
    }

    static func moveToTrash(_ expected: Installation) throws {
        guard isInstalled else { throw GuestInstallError("Open the installed AgentVM-Guest to uninstall it.") }
        try requireOwnedDirectory(applications)
        let lock = try installLock()
        defer { close(lock) }
        guard try installedBundle() == expected else {
            throw GuestInstallError("The installed app changed. Reopen AgentVM-Guest and try again.")
        }
        let loginItem = SMAppService.mainApp
        let wasRegistered = [.enabled, .requiresApproval].contains(loginItem.status)
        if wasRegistered { try loginItem.unregister() }
        do {
            guard try installedBundle() == expected else {
                throw GuestInstallError("The installed app changed before it could be moved to Trash.")
            }
            try FileManager.default.trashItem(at: destination, resultingItemURL: nil)
        } catch {
            if wasRegistered {
                throw GuestInstallError("Open at Login was turned off, but the app is still installed. Try again.")
            }
            throw error
        }
    }

    private static func installedBundle() throws -> Installation {
        let info = try ownedDirectoryInfo(destination)
        let identity = try signingIdentity(at: destination)
        let current = try ownedDirectoryInfo(destination)
        guard current.st_dev == info.st_dev, current.st_ino == info.st_ino else {
            throw GuestInstallError("The installed app changed during verification.")
        }
        return .init(device: info.st_dev, inode: info.st_ino, signingIdentity: identity)
    }

    static func installAndOpen(openAtLogin: Bool, replacing expected: GuestBuild? = nil) async throws {
        let files = FileManager.default
        try files.createDirectory(
            at: applications, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try requireOwnedDirectory(applications)
        let lock = try installLock()
        defer { close(lock) }
        let source = Bundle.main.bundleURL
        let identifier = try signingIdentity(at: source)
        if let expected {
            guard isFromSetupShare else {
                throw GuestInstallError("Open AgentVM Setup to replace the installed copy.")
            }
            try requireOwnedDirectory(destination)
            let current = try signingIdentity(at: destination)
            guard current == expected.identity, current != identifier else {
                throw GuestInstallError("The installed build has changed. Reopen this copy to compare the builds.")
            }
        }

        let work = applications.appending(path: ".AgentVM-Guest-\(UUID().uuidString)", directoryHint: .isDirectory)
        try files.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var keepPreviousCopy = false
        defer { if !keepPreviousCopy { try? files.removeItem(at: work) } }
        let staged = work.appending(path: destination.lastPathComponent, directoryHint: .isDirectory)
        try files.copyItem(at: source, to: staged)
        try validate(staged, identity: identifier)
        if let expected {
            try await quitInstalledCopy()
            try requireOwnedDirectory(destination)
            try validate(destination, identity: expected.identity)
            try validate(staged, identity: identifier)
            guard renamex_np(staged.path, destination.path, UInt32(RENAME_SWAP)) == 0 else {
                throw GuestInstallError("Could not replace AgentVM-Guest in Applications.")
            }
        } else if renamex_np(staged.path, destination.path, UInt32(RENAME_EXCL)) != 0 {
            guard errno == EEXIST else {
                throw GuestInstallError("Could not install AgentVM-Guest in Applications.")
            }
            try requireOwnedDirectory(destination)
            guard try signingIdentity(at: destination) == identifier else {
                throw GuestInstallError("AgentVM-Guest is now installed. Reopen this copy to compare the builds.")
            }
            if openAtLogin, !runningCopies.isEmpty {
                throw GuestInstallError(
                    "AgentVM-Guest is already running. Choose Open at Login from its menu bar item.")
            }
        }

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.allowsRunningApplicationSubstitution = false
        configuration.createsNewApplicationInstance = runningCopies.isEmpty
        if expected != nil {
            configuration.arguments = [updateCompletedArgument]
        } else if openAtLogin {
            configuration.arguments = ["--open-at-login"]
        } else {
            configuration.arguments = [showSetupArgument]
        }
        do {
            _ = try await NSWorkspace.shared.openApplication(at: destination, configuration: configuration)
        } catch {
            if expected != nil, !restorePreviousCopy(at: staged, replacing: identifier) {
                keepPreviousCopy = true
                throw GuestInstallError("Could not reopen AgentVM-Guest. The previous copy is at \(staged.path).")
            }
            throw error
        }
    }

    private static func restorePreviousCopy(at staged: URL, replacing identity: Data) -> Bool {
        guard (try? validate(destination, identity: identity)) != nil else { return false }
        return renamex_np(staged.path, destination.path, UInt32(RENAME_SWAP)) == 0
    }

    private static var runningCopies: [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter {
            !$0.isTerminated && $0.bundleIdentifier == "local.agentctl.AgentVM.Guest"
                && $0.bundleURL?.standardizedFileURL.path == destination.standardizedFileURL.path
        }
    }

    private static func quitInstalledCopy() async throws {
        for copy in runningCopies { _ = copy.terminate() }
        let deadline = ContinuousClock.now + .seconds(5)
        while !runningCopies.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(100)) }
        guard runningCopies.isEmpty else {
            throw GuestInstallError(
                "Quit AgentVM-Guest from its menu bar, then choose Replace & Connect again.")
        }
    }

    private static func installLock() throws -> Int32 {
        let path = applications.appending(path: ".agentvm-guest-install.lock").path
        let descriptor = open(path, O_CREAT | O_CLOEXEC | O_RDWR | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw GuestInstallError("Could not lock the AgentVM-Guest installation.") }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG,
            info.st_mode & 0o022 == 0, flock(descriptor, LOCK_EX | LOCK_NB) == 0
        else {
            close(descriptor)
            throw GuestInstallError("Another AgentVM-Guest installation is in progress.")
        }
        return descriptor
    }

    private static func requireOwnedDirectory(_ url: URL) throws {
        _ = try ownedDirectoryInfo(url)
    }

    private static func ownedDirectoryInfo(_ url: URL) throws -> stat {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
            info.st_uid == geteuid(), info.st_mode & 0o022 == 0
        else {
            throw GuestInstallError("AgentVM-Guest needs an Applications folder owned by this macOS user.")
        }
        return info
    }

    private nonisolated static func signingIdentity(at url: URL) throws -> Data {
        var code: SecStaticCode?
        var info: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate)
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess,
            let code, SecStaticCodeCheckValidity(code, flags, nil) == errSecSuccess,
            SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
            let details = info as? [String: Any],
            details[kSecCodeInfoIdentifier as String] as? String == "local.agentctl.AgentVM.Guest",
            let identity = details[kSecCodeInfoUnique as String] as? Data
        else {
            throw GuestInstallError("Could not validate the AgentVM-Guest app signature.")
        }
        return identity
    }

    private nonisolated static func build(at url: URL) -> GuestBuild? {
        guard let identity = try? signingIdentity(at: url) else { return nil }
        let metadata = url.appending(path: "Contents/Resources/GuestBuildRevision.txt")
        let revision = try? readMetadata(at: metadata).flatMap(GuestBuild.parseRevision)
        let fingerprint = try? readMetadata(
            at: url.appending(path: "Contents/Resources/GuestBuildFingerprint.txt")
        ).flatMap(GuestBuild.parseFingerprint)
        return GuestBuild(identity: identity, revision: revision, fingerprint: fingerprint)
    }

    private nonisolated static func readMetadata(at url: URL) throws -> Data? {
        let (file, size) = try GuestDeveloperToolsJob.openFile(url)
        defer { try? file.close() }
        let limit = GuestBuild.maximumRevisionBytes
        guard size <= Int64(limit), let data = try file.read(upToCount: limit + 1) else { return nil }
        return data
    }

    private static func validate(_ url: URL, identity: Data) throws {
        guard Bundle(url: url)?.bundleIdentifier == Bundle.main.bundleIdentifier,
            try signingIdentity(at: url) == identity
        else {
            throw GuestInstallError("The AgentVM-Guest copy does not match the signed app on the setup volume.")
        }
    }
}

private struct GuestInstallError: LocalizedError {
    let message: String

    init(_ message: String) { self.message = message }

    var errorDescription: String? { message }
}
