import Darwin
import Foundation

struct GuestCodexCommand {
    private let files = FileManager.default
    private var home: URL { files.homeDirectoryForCurrentUser.resolvingSymlinksInPath() }
    var executable: URL { home.appending(path: ".local/bin/codex") }
    private var bin: URL { executable.deletingLastPathComponent() }
    private var standalone: URL { home.appending(path: ".codex/packages/standalone", directoryHint: .isDirectory) }
    private var offline: URL { standalone.appending(path: "agentvm-offline/codex") }
    private var package: URL { standalone.appending(path: "agentvm-offline/package") }
    private var packageExecutable: URL { package.appending(path: "bin/codex") }

    func selection() throws -> String? {
        var info = stat()
        if lstat(executable.path, &info) != 0 {
            guard errno == ENOENT else { throw GuestDeveloperToolsError("Could not inspect the Codex CLI path.") }
            let managedByPackageManager = ["/opt/homebrew/bin/codex", "/usr/local/bin/codex"].contains {
                files.isExecutableFile(atPath: $0)
            }
            guard !managedByPackageManager else { throw conflictingInstallation }
            return nil
        }
        guard info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFLNK else { throw conflictingInstallation }
        let link = try files.destinationOfSymbolicLink(atPath: executable.path)
        let target = absoluteTarget(link)
        let managed = [
            offline, packageExecutable, standalone.appending(path: "current/bin/codex"),
            standalone.appending(path: "current/codex"),
        ]
        guard managed.contains(where: { $0.path == target }) else { throw conflictingInstallation }
        return link
    }

    func version(of binary: URL, using commands: GuestDeveloperToolsCommand) throws -> String {
        let output = try commands.run(binary.path, ["--version"], timeout: .seconds(20)).output
        guard let version = GuestToolInstallation.reportedVersion(output, prefix: "codex-cli ") else {
            throw GuestDeveloperToolsError("Could not verify the installed Codex CLI version.")
        }
        return version
    }

    func makeOfflineCandidate() throws -> URL {
        let directory = offline.deletingLastPathComponent()
        try prepare(standalone)
        let marker = directory.appending(path: ".agentvm-codex")
        if mkdir(directory.path, 0o700) == 0 {
            do {
                try Data("AgentVM Codex archive\n".utf8).write(to: marker, options: .withoutOverwriting)
            } catch {
                _ = rmdir(directory.path)
                throw error
            }
        } else {
            guard errno == EEXIST else { throw conflictingInstallation }
        }
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFDIR,
            info.st_mode & 0o777 == 0o700
        else { throw conflictingInstallation }
        let (file, size) = try GuestDeveloperToolsJob.openFile(marker)
        defer { try? file.close() }
        let signature = Data("AgentVM Codex archive\n".utf8)
        guard size == signature.count, fstat(file.fileDescriptor, &info) == 0, info.st_uid == geteuid(),
            try file.read(upToCount: signature.count) == signature
        else { throw conflictingInstallation }
        return directory.appending(path: ".codex-\(UUID().uuidString)")
    }

    func installOffline(_ candidate: URL, replacing previous: String?) throws {
        if let previous, absoluteTarget(previous) != offline.path {
            throw GuestDeveloperToolsError("Choose the full Codex package to update this installation.")
        }
        guard candidate.deletingLastPathComponent().path == offline.deletingLastPathComponent().path,
            try selection() == previous
        else { throw conflictingInstallation }
        var info = stat()
        if lstat(offline.path, &info) == 0 {
            guard info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG,
                rename(candidate.path, offline.path) == 0
            else { throw conflictingInstallation }
        } else {
            guard errno == ENOENT,
                renameatx_np(AT_FDCWD, candidate.path, AT_FDCWD, offline.path, UInt32(RENAME_EXCL)) == 0
            else { throw conflictingInstallation }
        }
        try select(offline, replacing: previous)
    }

    func installPackage(_ candidate: URL, replacing previous: String?) throws {
        guard candidate.deletingLastPathComponent() == package.deletingLastPathComponent(),
            try selection() == previous
        else { throw conflictingInstallation }
        let helper = bin.appending(path: "codex-code-mode-host")
        let helperTarget = package.appending(path: "bin/codex-code-mode-host")
        var info = stat()
        let oldHelper: String?
        if lstat(helper.path, &info) == 0 {
            guard info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFLNK else { throw conflictingInstallation }
            let link = try files.destinationOfSymbolicLink(atPath: helper.path)
            let allowed = [
                helperTarget, offline.deletingLastPathComponent().appending(path: helper.lastPathComponent),
                standalone.appending(path: "current/bin/codex-code-mode-host"),
            ]
            guard allowed.contains(where: { $0.path == absoluteTarget(link) }) else { throw conflictingInstallation }
            oldHelper = link
        } else {
            guard errno == ENOENT else { throw conflictingInstallation }
            oldHelper = nil
        }
        let replacing = lstat(package.path, &info) == 0
        if replacing {
            guard info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFDIR,
                files.fileExists(atPath: package.appending(path: ".agentvm-package").path)
            else { throw conflictingInstallation }
        } else if errno != ENOENT {
            throw conflictingInstallation
        }
        try Data().write(to: candidate.appending(path: ".agentvm-package"), options: .withoutOverwriting)
        try prepare(bin)
        let mode = replacing ? RENAME_SWAP : RENAME_EXCL
        guard renamex_np(candidate.path, package.path, UInt32(mode)) == 0 else { throw conflictingInstallation }
        do {
            try select(helperTarget, at: helper, replacing: oldHelper)
            do {
                try select(packageExecutable, replacing: previous)
            } catch {
                if let oldHelper {
                    let original = URL(fileURLWithPath: absoluteTarget(oldHelper))
                    try select(original, at: helper, replacing: helperTarget.path)
                } else if (try? files.destinationOfSymbolicLink(atPath: helper.path)) == helperTarget.path {
                    try files.removeItem(at: helper)
                }
                throw error
            }
        } catch {
            if replacing {
                guard renamex_np(candidate.path, package.path, UInt32(RENAME_SWAP)) == 0 else {
                    throw GuestDeveloperToolsError("Could not restore the previous Codex package.")
                }
            } else {
                try files.removeItem(at: package)
            }
            throw error
        }
    }

    private func select(_ target: URL, replacing previous: String?) throws {
        try prepare(bin)
        guard try selection() == previous else { throw conflictingInstallation }
        try select(target, at: executable, replacing: previous)
    }

    private func select(_ target: URL, at executable: URL, replacing previous: String?) throws {
        if let previous, absoluteTarget(previous) == target.path { return }
        let temporary = bin.appending(path: ".codex-\(UUID().uuidString)")
        try files.createSymbolicLink(atPath: temporary.path, withDestinationPath: target.path)
        var removeTemporary = true
        defer { if removeTemporary { try? files.removeItem(at: temporary) } }
        let mode = previous == nil ? RENAME_EXCL : RENAME_SWAP
        guard renameatx_np(AT_FDCWD, temporary.path, AT_FDCWD, executable.path, UInt32(mode)) == 0 else {
            throw conflictingInstallation
        }
        if let previous, (try? files.destinationOfSymbolicLink(atPath: temporary.path)) != previous {
            // Preserve a path changed by another installer during the handoff.
            let stillOurLink = (try? files.destinationOfSymbolicLink(atPath: executable.path)) == target.path
            removeTemporary =
                stillOurLink
                && renameatx_np(AT_FDCWD, temporary.path, AT_FDCWD, executable.path, UInt32(RENAME_SWAP)) == 0
            throw conflictingInstallation
        }
    }

    private func absoluteTarget(_ link: String) -> String {
        let directory = URL(fileURLWithPath: bin.path, isDirectory: true)
        return URL(fileURLWithPath: link, relativeTo: directory).standardizedFileURL.path
    }

    private func prepare(_ directory: URL) throws {
        guard directory.resolvingSymlinksInPath().path == directory.path else { throw conflictingInstallation }
        try files.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFDIR,
            info.st_mode & 0o022 == 0
        else { throw conflictingInstallation }
    }

    private var conflictingInstallation: GuestDeveloperToolsError {
        GuestDeveloperToolsError(
            "An existing Codex CLI installation or path needs attention. Use its original installer.")
    }
}
