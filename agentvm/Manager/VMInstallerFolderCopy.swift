import Darwin
import Foundation

enum VMInstallerFolderCopy {
    private final class Context {
        let sourceDevice: dev_t
        var failure: String?
        var cancelled = false

        init(sourceDevice: dev_t) { self.sourceDevice = sourceDevice }
    }

    private static let lockedFlags = UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND | SF_NOUNLINK)

    static func sourceStatus(_ url: URL) throws -> stat {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_uid == geteuid(), info.st_flags & lockedFlags == 0,
            info.st_mode & S_IFMT == S_IFREG || info.st_mode & S_IFMT == S_IFDIR,
            FileManager.default.isReadableFile(atPath: url.path)
        else { throw AgentVMError("Choose a readable file or folder you own for “\(url.lastPathComponent)”.") }
        return info
    }

    static func copy(_ source: URL, to destination: URL, identity: stat) throws {
        let physical = URL(filePath: try physicalPath(source), directoryHint: .isDirectory)
        let staging = try physicalPath(destination.deletingLastPathComponent())
        try checkAncestors(of: staging, against: identity)
        let before = try sourceStatus(physical)
        guard matches(before, identity), before.st_mode & S_IFMT == S_IFDIR else {
            throw AgentVMError("“\(source.lastPathComponent)” changed while preparing to share it.")
        }
        guard let state = copyfile_state_alloc() else {
            throw AgentVMError("Could not prepare to copy “\(source.lastPathComponent)”.")
        }
        defer { copyfile_state_free(state) }
        let context = Context(sourceDevice: before.st_dev)
        let pointer = Unmanaged.passUnretained(context).toOpaque()
        let callback = unsafeBitCast(copyStatus, to: UnsafeRawPointer.self)
        guard copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), pointer) == 0,
            copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), callback) == 0
        else { throw AgentVMError("Could not prepare to copy “\(source.lastPathComponent)”.") }
        let flags = copyfile_flags_t(COPYFILE_RECURSIVE | COPYFILE_CLONE | COPYFILE_NOFOLLOW | COPYFILE_DATA_SPARSE)
        let result = copyfile(physical.path, destination.path, state, flags)
        if context.cancelled { throw CancellationError() }
        guard result == 0, context.failure == nil else {
            let failure = context.failure ?? String(cString: strerror(errno))
            throw AgentVMError("Could not share “\(source.lastPathComponent)”. \(failure)")
        }
        let after = try sourceStatus(source)
        guard matches(after, identity), try sourceStatus(destination).st_mode & S_IFMT == S_IFDIR else {
            throw AgentVMError("“\(source.lastPathComponent)” changed while it was being shared.")
        }
    }

    private static func physicalPath(_ url: URL) throws -> String {
        guard let path = realpath(url.path, nil) else {
            throw AgentVMError("Could not resolve “\(url.lastPathComponent)”.")
        }
        defer { free(path) }
        return String(cString: path)
    }

    private static func checkAncestors(of staging: String, against source: stat) throws {
        var ancestor = staging
        while true {
            var info = stat()
            guard stat(ancestor, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
                throw AgentVMError("Could not verify the installer staging folder.")
            }
            guard info.st_dev != source.st_dev || info.st_ino != source.st_ino else {
                throw AgentVMError("Choose a folder outside the VM’s installer staging path.")
            }
            if ancestor == "/" { return }
            ancestor = (ancestor as NSString).deletingLastPathComponent
        }
    }

    private static func matches(_ first: stat, _ second: stat) -> Bool {
        first.st_dev == second.st_dev && first.st_ino == second.st_ino && first.st_mode == second.st_mode
            && first.st_mtimespec.tv_sec == second.st_mtimespec.tv_sec
            && first.st_mtimespec.tv_nsec == second.st_mtimespec.tv_nsec
            && first.st_ctimespec.tv_sec == second.st_ctimespec.tv_sec
            && first.st_ctimespec.tv_nsec == second.st_ctimespec.tv_nsec
    }

    private static let copyStatus: copyfile_callback_t = { kind, stage, _, source, destination, rawContext in
        guard let rawContext else { return COPYFILE_QUIT }
        let context = Unmanaged<Context>.fromOpaque(rawContext).takeUnretainedValue()
        if stage == COPYFILE_FINISH, kind == COPYFILE_RECURSE_DIR {
            guard let destination, fchmodat(AT_FDCWD, destination, 0o700, AT_SYMLINK_NOFOLLOW) == 0 else {
                context.failure = "Could not set permissions on the staged folder."
                return COPYFILE_QUIT
            }
        }
        if Task.isCancelled {
            context.cancelled = true
            return COPYFILE_QUIT
        }
        if stage == COPYFILE_ERR {
            context.failure = String(cString: strerror(errno))
            return COPYFILE_QUIT
        }
        if stage == COPYFILE_START, kind == COPYFILE_RECURSE_DIR_CLEANUP {
            // Keep the staged folder writable for cleanup instead of restoring the source mode.
            return COPYFILE_SKIP
        }
        if stage == COPYFILE_START, kind == COPYFILE_RECURSE_DIR || kind == COPYFILE_RECURSE_FILE {
            var info = stat()
            guard let source, lstat(source, &info) == 0, info.st_dev == context.sourceDevice,
                info.st_flags & lockedFlags == 0, [S_IFDIR, S_IFREG, S_IFLNK].contains(info.st_mode & S_IFMT)
            else {
                context.failure = "The folder contains a locked item, a mount point, or an unsupported file type."
                return COPYFILE_QUIT
            }
        }
        return COPYFILE_CONTINUE
    }
}
