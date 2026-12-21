import Darwin
import Foundation

enum VMDiskUsage {
    enum Target: Hashable, Sendable {
        case vm(UUID)
        case baseRevision(UUID)
    }

    struct File: Sendable {
        fileprivate struct Identity: Hashable, Sendable {
            let device: dev_t
            let inode: ino_t
        }

        fileprivate let identity: Identity
        let bytes: Int64
    }

    struct Summary {
        let bytes: Int64?
        let measured: Int
        let count: Int
    }

    static func measure(_ targets: Set<Target>, in library: VMLibrary) async -> [Target: File] {
        let worker = Task.detached(priority: .utility) { read(targets, in: library) }
        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    static func summarize(_ targets: Set<Target>, from files: [Target: File], catalogComplete: Bool = true) -> Summary {
        let measured = targets.compactMap { files[$0] }
        var seen: Set<File.Identity> = []
        var bytes: Int64 = 0
        for file in measured where seen.insert(file.identity).inserted {
            let (total, overflow) = bytes.addingReportingOverflow(file.bytes)
            guard !overflow else { return .init(bytes: nil, measured: measured.count, count: targets.count) }
            bytes = total
        }
        let hasValue = !measured.isEmpty || targets.isEmpty && catalogComplete
        return .init(bytes: hasValue ? bytes : nil, measured: measured.count, count: targets.count)
    }

    private static func read(_ targets: Set<Target>, in library: VMLibrary) -> [Target: File] {
        let root = open(library.root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { return [:] }
        defer { close(root) }
        var opened = stat()
        guard fstat(root, &opened) == 0, isOwnedDirectory(opened) else { return [:] }

        var files: [Target: File] = [:]
        for target in targets {
            guard !Task.isCancelled else { return [:] }
            files[target] = read(target, in: root)
        }
        var current = stat()
        guard lstat(library.root.path, &current) == 0, isOwnedDirectory(current),
            current.st_dev == opened.st_dev, current.st_ino == opened.st_ino
        else { return [:] }
        return files
    }

    private static func read(_ target: Target, in root: Int32) -> File? {
        let folder: String
        let id: UUID
        switch target {
        case .vm(let vmID): (folder, id) = ("vms", vmID)
        case .baseRevision(let revisionID): (folder, id) = ("bases", revisionID)
        }
        guard let catalog = openDirectory(folder, in: root) else { return nil }
        defer { close(catalog) }
        guard let item = openDirectory(id.uuidString, in: catalog) else { return nil }
        defer { close(item) }
        var info = stat()
        guard fstatat(item, "disk.asif", &info, AT_SYMLINK_NOFOLLOW) == 0,
            info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_mode & 0o022 == 0,
            info.st_blocks >= 0
        else { return nil }
        let (bytes, overflow) = info.st_blocks.multipliedReportingOverflow(by: 512)
        return overflow ? nil : File(identity: .init(device: info.st_dev, inode: info.st_ino), bytes: bytes)
    }

    private static func openDirectory(_ name: String, in parent: Int32) -> Int32? {
        let descriptor = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        var info = stat()
        guard fstat(descriptor, &info) == 0, isOwnedDirectory(info) else {
            close(descriptor)
            return nil
        }
        return descriptor
    }

    private static func isOwnedDirectory(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFDIR && info.st_uid == geteuid() && info.st_mode & 0o022 == 0
    }
}
