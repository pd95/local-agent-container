import Darwin
import Foundation

struct VMDeveloperToolsRun: Sendable {
    struct MediaIdentity: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
    }
    let directory: URL
    let statusFile: URL
    let id: UUID

    init(runtime: VMRuntime, id: UUID) {
        directory = runtime.directory.appending(path: "developer-tools-\(id.uuidString)", directoryHint: .isDirectory)
        statusFile = runtime.directory.appending(path: "developer-tools-status.json")
        self.id = id
    }

    func prepare(_ selections: [GuestDeveloperTool: URL]) throws -> MediaIdentity {
        let files = FileManager.default
        try files.createDirectory(
            at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let identity = try mediaIdentity()
        do {
            var media: [GuestDeveloperToolsJob.Media] = []
            // Install standalone CLT first so the Xcode app can finish independently.
            for tool in [GuestDeveloperTool.commandLineTools, .xcode] {
                guard let selected = selections[tool] else { continue }
                try Task.checkCancellation()
                let installer = try tool.installer(at: selected)
                let filename = "\(tool.rawValue).\(installer.format)"
                let destination = directory.appending(path: filename)
                try VMBaseStore.copyFile(at: installer.url, to: destination, mode: 0o400)
                let (file, size) = try GuestDeveloperToolsJob.openFile(destination)
                defer { try? file.close() }
                let digest = try GuestDeveloperToolsJob.digest(of: file, bytes: size)
                media.append(.init(tool: tool, format: installer.format, bytes: size, digest: digest))
            }
            let job = GuestDeveloperToolsJob(id: id, media: media)
            guard job.isValid else { throw AgentVMError("Choose at least one developer tools installer.") }
            let request = directory.appending(path: GuestDeveloperToolsJob.filename)
            try JSONEncoder().encode(job).write(to: request, options: .atomic)
            try write(.init(jobID: id, phase: .waitingForGuest))
            return identity
        } catch {
            try? removeMedia(matching: identity)
            throw error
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
        let location = runtime.directory.appending(path: "developer-tools-status.json")
        guard let (file, size) = try? GuestDeveloperToolsJob.openFile(location) else { return nil }
        defer { try? file.close() }
        guard size <= 4096, let data = try? file.read(upToCount: 4097), data.count <= 4096,
            let report = try? JSONDecoder().decode(GuestDeveloperToolsReport.self, from: data), report.isValid
        else { return nil }
        if !report.phase.isFinished, runtime.status()?.id != report.jobID {
            var interrupted = report
            interrupted.phase = .interrupted
            return interrupted
        }
        return report
    }
}
