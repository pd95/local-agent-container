import Darwin
import Foundation

struct GuestInstallerFile {
    private let url: URL
    private let file: FileHandle
    private let identity: stat

    init(_ url: URL) throws {
        let (file, _) = try GuestDeveloperToolsJob.openFile(url)
        var info = stat()
        guard fstat(file.fileDescriptor, &info) == 0 else {
            throw GuestDeveloperToolsError("Could not verify \(url.lastPathComponent).")
        }
        self.url = url
        self.file = file
        identity = info
    }

    init(_ media: GuestDeveloperToolsJob.Media, in directory: URL) throws {
        guard media.isValid else { throw GuestDeveloperToolsError("The installer description is invalid.") }
        try self.init(directory.appending(path: media.fileName))
        guard identity.st_size == media.bytes,
            try GuestDeveloperToolsJob.digest(of: file, bytes: media.bytes) == media.digest
        else { throw GuestDeveloperToolsError("The selected installer changed before installation.") }
        _ = try checkedURL()
    }

    init(_ media: GuestInstallerWire.Media, in directory: URL) throws {
        guard media.isValid else { throw GuestDeveloperToolsError("The installer description is invalid.") }
        try self.init(directory.appending(path: media.fileName))
        guard identity.st_size == media.bytes,
            try GuestDeveloperToolsJob.digest(of: file, bytes: media.bytes) == media.digest
        else { throw GuestDeveloperToolsError("The selected installer changed before installation.") }
        _ = try checkedURL()
    }

    func checkedURL() throws -> URL {
        var opened = stat()
        var current = stat()
        guard fstat(file.fileDescriptor, &opened) == 0, lstat(url.path, &current) == 0,
            matches(opened), matches(current)
        else { throw GuestDeveloperToolsError("The selected installer changed before installation.") }
        return url
    }

    private func matches(_ current: stat) -> Bool {
        current.st_mode & S_IFMT == S_IFREG
            && current.st_dev == identity.st_dev && current.st_ino == identity.st_ino
            && current.st_size == identity.st_size
            && current.st_mtimespec.tv_sec == identity.st_mtimespec.tv_sec
            && current.st_mtimespec.tv_nsec == identity.st_mtimespec.tv_nsec
            && current.st_ctimespec.tv_sec == identity.st_ctimespec.tv_sec
            && current.st_ctimespec.tv_nsec == identity.st_ctimespec.tv_nsec
    }
}
