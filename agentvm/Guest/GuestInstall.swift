import AppKit
import Darwin
import Security

@MainActor
enum GuestInstall {
    private static let applications = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: "Applications", directoryHint: .isDirectory)
    private static let destination = applications.appending(path: "AgentVM-Guest.app", directoryHint: .isDirectory)

    static var isInstalled: Bool {
        Bundle.main.bundleURL.standardizedFileURL.path == destination.standardizedFileURL.path
    }

    static func installAndOpen(openAtLogin: Bool) async throws {
        let files = FileManager.default
        try files.createDirectory(
            at: applications, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try requireOwnedDirectory(applications)
        let source = Bundle.main.bundleURL
        let identifier = try signingIdentity(at: source)
        let work = applications.appending(path: ".AgentVM-Guest-\(UUID().uuidString)", directoryHint: .isDirectory)
        try files.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: work) }
        let staged = work.appending(path: destination.lastPathComponent, directoryHint: .isDirectory)
        try files.copyItem(at: source, to: staged)
        try validate(staged, identity: identifier)
        if renamex_np(staged.path, destination.path, UInt32(RENAME_EXCL)) != 0 {
            guard errno == EEXIST else { throw GuestInstallError("Could not install AgentVM-Guest in Applications.") }
            try requireOwnedDirectory(destination)
            try validate(destination, identity: identifier)
        }
        if NSWorkspace.shared.runningApplications.contains(where: {
            !$0.isTerminated && $0.bundleURL?.standardizedFileURL.path == destination.standardizedFileURL.path
        }) {
            if openAtLogin {
                throw GuestInstallError(
                    "AgentVM-Guest is already running. Choose Open at Login from its menu bar item.")
            }
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.allowsRunningApplicationSubstitution = false
        configuration.createsNewApplicationInstance = true
        if openAtLogin { configuration.arguments = ["--open-at-login"] }
        _ = try await NSWorkspace.shared.openApplication(at: destination, configuration: configuration)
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
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess,
            let code, SecStaticCodeCheckValidity(code, [], nil) == errSecSuccess,
            SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
            let details = info as? [String: Any], let identity = details[kSecCodeInfoUnique as String] as? Data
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
