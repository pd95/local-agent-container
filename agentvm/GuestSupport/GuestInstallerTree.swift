import CryptoKit
import Darwin
import Foundation

struct GuestInstallerTree: Equatable, Sendable {
    let digest: String
    let bytes: Int64

    static func applications(in directory: URL) throws -> [URL] {
        var folders = [directory]
        var apps: [URL] = []
        while let folder = folders.popLast() {
            let entries = try FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles])
            for url in entries {
                let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard values.isDirectory == true, values.isSymbolicLink != true else { continue }
                if url.pathExtension.lowercased() == "app" {
                    apps.append(url)
                } else if url.pathExtension.isEmpty {
                    folders.append(url)
                }
            }
        }
        return apps.sorted { $0.path < $1.path }
    }

    init(_ root: URL) throws {
        let files = FileManager.default
        let boundary = root.resolvingSymlinksInPath().path + "/"
        let invalid = GuestDeveloperToolsError("The application contains an unsafe or unreadable item.")
        var pending: [(URL, String)] = [(root, "")]
        var total: Int64 = 0
        var hash = SHA256()
        while let (url, path) = pending.popLast() {
            try Task.checkCancellation()
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw invalid }
            let type = info.st_mode & S_IFMT
            hash.update(data: Data("\(type):\(path)\0".utf8))
            switch type {
            case S_IFDIR:
                let children = try files.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
                for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                    pending.append((child, path + "/" + child.lastPathComponent))
                }
            case S_IFREG:
                guard info.st_size >= 0, info.st_size <= Int64.max - total else { throw invalid }
                total += info.st_size
                if info.st_size > 0 {
                    let (file, size) = try GuestDeveloperToolsJob.openFile(url)
                    let digest = try GuestDeveloperToolsJob.digest(of: file, bytes: size)
                    try file.close()
                    hash.update(data: Data(digest.utf8))
                }
            case S_IFLNK:
                let link = try files.destinationOfSymbolicLink(atPath: url.path)
                guard !link.hasPrefix("/"), url.resolvingSymlinksInPath().path.hasPrefix(boundary),
                    files.fileExists(atPath: url.path)
                else { throw invalid }
                hash.update(data: Data(link.utf8))
            default: throw invalid
            }
        }
        guard total > 0 else { throw invalid }
        bytes = total
        digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
