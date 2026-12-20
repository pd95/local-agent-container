import AppKit
import Darwin
import Security

@MainActor
enum GuestInstall {
    static let updateCompletedArgument = "--guest-update-completed"
    static let showSetupArgument = "--guest-show-setup"

    private static let applications = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: "Applications", directoryHint: .isDirectory)
    private static let destination = applications.appending(path: "AgentVM-Guest.app", directoryHint: .isDirectory)

    static var isInstalled: Bool {
        Bundle.main.bundleURL.standardizedFileURL.path == destination.standardizedFileURL.path
    }

    static var mayUpdate: Bool {
        let source = GuestDeveloperToolsJob.guestVolume.appending(path: "AgentVM Setup/AgentVM-Guest.app")
        return Bundle.main.bundleURL.standardizedFileURL.path == source.path
            && FileManager.default.fileExists(atPath: destination.path)
    }

    static func installAndOpen(openAtLogin: Bool, replaceExisting: Bool = false) async throws {
        let files = FileManager.default
        try files.createDirectory(
            at: applications, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try requireOwnedDirectory(applications)
        let lock = try installLock()
        defer { close(lock) }
        let source = Bundle.main.bundleURL
        let identifier = try signingIdentity(at: source)
        let work = applications.appending(path: ".AgentVM-Guest-\(UUID().uuidString)", directoryHint: .isDirectory)
        try files.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var keepPreviousCopy = false
        defer { if !keepPreviousCopy { try? files.removeItem(at: work) } }
        let staged = work.appending(path: destination.lastPathComponent, directoryHint: .isDirectory)
        try files.copyItem(at: source, to: staged)
        try validate(staged, identity: identifier)
        var swapped = false
        if renamex_np(staged.path, destination.path, UInt32(RENAME_EXCL)) != 0 {
            guard errno == EEXIST else { throw GuestInstallError("Could not install AgentVM-Guest in Applications.") }
            try requireOwnedDirectory(destination)
            let previous = try signingIdentity(at: destination)
            if previous != identifier {
                guard replaceExisting, mayUpdate else {
                    throw GuestInstallError("Open AgentVM Setup and choose Update & Connect to replace the older copy.")
                }
                try await quitInstalledCopy()
                try requireOwnedDirectory(destination)
                try validate(destination, identity: previous)
                try validate(staged, identity: identifier)
                guard renamex_np(staged.path, destination.path, UInt32(RENAME_SWAP)) == 0 else {
                    throw GuestInstallError("Could not replace AgentVM-Guest in Applications.")
                }
                swapped = true
            }
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.allowsRunningApplicationSubstitution = false
        if !runningCopies.isEmpty, !swapped {
            if replaceExisting {
                _ = try await NSWorkspace.shared.openApplication(at: destination, configuration: configuration)
            } else if openAtLogin {
                throw GuestInstallError(
                    "AgentVM-Guest is already running. Choose Open at Login from its menu bar item.")
            }
            return
        }
        configuration.createsNewApplicationInstance = true
        if swapped {
            configuration.arguments = [updateCompletedArgument]
        } else if replaceExisting {
            configuration.arguments = [showSetupArgument]
        } else if openAtLogin {
            configuration.arguments = ["--open-at-login"]
        }
        do {
            _ = try await NSWorkspace.shared.openApplication(at: destination, configuration: configuration)
        } catch {
            if swapped, !restorePreviousCopy(at: staged, replacing: identifier) {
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
            throw GuestInstallError("Quit the old AgentVM-Guest from its menu bar, then choose Update & Connect again.")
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
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
            info.st_uid == geteuid(), info.st_mode & 0o022 == 0
        else {
            throw GuestInstallError("AgentVM-Guest needs an Applications folder owned by this macOS user.")
        }
    }

    private static func signingIdentity(at url: URL) throws -> Data {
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
