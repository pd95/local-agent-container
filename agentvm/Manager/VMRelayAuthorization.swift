import Darwin
import Foundation

struct VMRelayAuthorization: Codable, Equatable, Sendable {
    let id: UUID
    let vm: UUID
    let registration: UUID
    let guestUser: UInt32
}

struct VMRelayStatus: Codable, Equatable, Sendable {
    enum Phase: String, Codable, Sendable {
        case waiting, starting, ready, stopping, ended, unavailable, command
    }

    let phase: Phase
    let saved: Bool
    let detail: String

    var runnerActive: Bool { [.starting, .ready, .stopping].contains(phase) }
}

extension VMRuntime {
    private var relayDirectory: URL { directory.appending(path: "relay", directoryHint: .isDirectory) }
    private var relayPermission: URL { relayDirectory.appending(path: "permission.json") }

    func relayAuthorization() throws -> VMRelayAuthorization? {
        var info = stat()
        if lstat(relayDirectory.path, &info) != 0, errno == ENOENT { return nil }
        try requirePrivateRelayDirectory()
        if lstat(relayPermission.path, &info) != 0, errno == ENOENT { return nil }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_size <= 4096 else {
            throw AgentVMError("The saved relay permission could not be read safely.")
        }
        let permission = try library.read(VMRelayAuthorization.self, from: relayPermission)
        // A copied instance must never inherit another VM's relay permission.
        guard permission.vm == record.id, permission.guestUser != 0 else { return nil }
        return permission
    }

    func authorizeRelay(_ permission: VMRelayAuthorization) throws {
        guard record.isCloneSource, permission.vm == record.id, permission.guestUser != 0 else {
            throw AgentVMError("The relay requires an ordinary VM and a signed-in guest user.")
        }
        try library.requireOwnedDirectory(directory)
        let lock = try VMFileLock(at: directory.appending(path: "relay.lock"), wait: true)
        defer { lock.release() }
        try FileManager.default.createDirectory(
            at: relayDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try requirePrivateRelayDirectory()
        try library.write(permission, to: relayPermission)
    }

    func disableRelay() throws {
        try library.requireOwnedDirectory(directory)
        let lock = try VMFileLock(at: directory.appending(path: "relay.lock"), wait: true)
        defer { lock.release() }
        var info = stat()
        if lstat(relayDirectory.path, &info) != 0, errno == ENOENT { return }
        try requirePrivateRelayDirectory()
        do { try FileManager.default.removeItem(at: relayPermission) } catch CocoaError.fileNoSuchFile {}
    }

    private func requirePrivateRelayDirectory() throws {
        var info = stat()
        guard lstat(relayDirectory.path, &info) == 0, info.st_uid == geteuid(),
            info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o077 == 0
        else { throw AgentVMError("The saved relay permission requires a private VM directory.") }
    }
}
