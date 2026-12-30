import Darwin
import Foundation

// Only the installed Guest runs this work. The heartbeat uses a cached answer and never waits on VirtioFS.
@MainActor
final class GuestWorkspaceWorker {
    private var request: GuestWorkspace.Request?
    private var task: Task<GuestWorkspace.Report?, Never>?
    private var report: GuestWorkspace.Report?
    private var nextCheck = ContinuousClock.now
    private var opened: [UUID: Bool] = [:]
    private var revealDeadline: ContinuousClock.Instant?

    func stop() {
        if let backing = request?.reveal, opened[backing] == nil { opened[backing] = false }
        revealDeadline = nil
        task?.cancel()
        request = nil
        report = nil
    }

    func receive(_ next: GuestWorkspace.Request, open: @escaping (URL) -> Bool) {
        if request != next {
            stop()
            request = next
            nextCheck = .now
            if next.reveal != nil { revealDeadline = .now + .seconds(10) }
        }
        guard task == nil, .now >= nextCheck else { return }
        let job = Task.detached(priority: .utility) {
            GuestWorkspaceLinks().reconcile(next)
        }
        task = job
        Task { [weak self] in
            var result = await job.value
            guard let self else { return }
            task = nil
            guard !job.isCancelled, request == next else { return }
            if let project = next.revealProject, result?.states[project.id] == .ready {
                if opened[project.backing] == nil {
                    let folder = URL(filePath: project.target, directoryHint: .isDirectory)
                    opened[project.backing] = revealDeadline.map { .now < $0 } == true && open(folder)
                }
                result?.opened = opened[project.backing]
            }
            report = result
            nextCheck = .now + .seconds(2)
        }
    }

    func current() -> GuestWorkspace.Report? {
        guard .now < nextCheck + .seconds(4) else { return nil }
        return report
    }
}

struct GuestWorkspaceLinks {
    private struct Link: Codable, Equatable {
        let project: GuestWorkspace.Project
        let inode: UInt64
        let created: Int
        let nanoseconds: Int

        init(project: GuestWorkspace.Project, info: stat) {
            self.project = project
            inode = info.st_ino
            created = info.st_birthtimespec.tv_sec
            nanoseconds = info.st_birthtimespec.tv_nsec
        }
    }

    let home: URL
    let preferences: UserDefaults
    let visible: () -> Set<String>
    let verify: (GuestWorkspace.Project) -> Bool
    private let key = "managedWorkspaceLinks"

    init(
        home: URL = FileManager.default.homeDirectoryForCurrentUser, preferences: UserDefaults = .standard,
        visible: @escaping () -> Set<String> = {
            let volume = GuestSharedFiles.volume.path
            return Set((try? FileManager.default.contentsOfDirectory(atPath: volume)) ?? [])
        },
        verify: @escaping (GuestWorkspace.Project) -> Bool = { project in
            let directory = URL(filePath: project.target, directoryHint: .isDirectory)
            return (try? GuestDeveloperToolsJob.verifyInstallerMount(at: directory)) != nil
        }
    ) {
        self.home = home
        self.preferences = preferences
        self.visible = visible
        self.verify = verify
    }

    func reconcile(_ request: GuestWorkspace.Request) -> GuestWorkspace.Report? {
        guard request.valid, request.session.user == geteuid(), !Task.isCancelled else { return nil }
        let root = home.appending(path: "workspace", directoryHint: .isDirectory)
        var states = Dictionary(uniqueKeysWithValues: request.projects.map { ($0.id, GuestWorkspace.State.blocked) })
        var cleaned: [UUID] = []
        func report() -> GuestWorkspace.Report {
            .init(
                boot: request.boot, session: request.session, revision: request.revision,
                root: root.path, states: states, cleaned: cleaned)
        }
        let parent = open(home.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { return report() }
        defer { close(parent) }
        if !request.projects.isEmpty, mkdirat(parent, "workspace", 0o700) != 0, errno != EEXIST { return report() }
        let directory = openat(parent, "workspace", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { return report() }
        defer { close(directory) }
        var info = stat()
        guard fstat(directory, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else { return report() }
        var links = (try? JSONDecoder().decode([Link].self, from: preferences.data(forKey: key) ?? Data())) ?? []
        defer {
            if let data = try? JSONEncoder().encode(links), preferences.data(forKey: key) != data {
                preferences.set(data, forKey: key)
            }
        }
        let names = request.projects.isEmpty ? [] : visible()
        guard !Task.isCancelled else { return nil }
        links.removeAll { link in
            guard !request.projects.contains(link.project), !Task.isCancelled else { return false }
            return retire(link, in: directory)
        }
        for project in request.retired ?? [] {
            guard !Task.isCancelled else { return nil }
            var info = stat()
            if fstatat(directory, project.name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                if errno == ENOENT { cleaned.append(project.backing) }
            } else if info.st_mode & S_IFMT != S_IFLNK {
                cleaned.append(project.backing)
            } else {
                let target = Array(project.target.utf8)
                var bytes = [UInt8](repeating: 0, count: target.count + 1)
                let count = readlinkat(directory, project.name, &bytes, bytes.count)
                if count >= 0, bytes.prefix(count) != target[...] { cleaned.append(project.backing) }
            }
        }
        for project in request.projects {
            guard !Task.isCancelled else { return nil }
            guard names.contains(project.mountName), verify(project) else {
                states[project.id] = .unavailable
                continue
            }
            guard !Task.isCancelled else { return nil }
            if let link = inspect(project, name: project.name, in: directory) {
                states[project.id] = links.contains(link) ? .ready : .collision
            } else if symlinkat(project.target, directory, project.name) == 0 {
                if let link = inspect(project, name: project.name, in: directory) {
                    links.append(link)
                    states[project.id] = .ready
                }
            } else if errno == EEXIST {
                states[project.id] = .collision
            }
        }
        return report()
    }

    private func inspect(_ project: GuestWorkspace.Project, name: String, in directory: Int32) -> Link? {
        guard project.valid else { return nil }
        var info = stat()
        guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFLNK,
            info.st_uid == geteuid()
        else { return nil }
        let target = Array(project.target.utf8)
        var bytes = [UInt8](repeating: 0, count: target.count + 1)
        guard readlinkat(directory, name, &bytes, bytes.count) == target.count,
            bytes.prefix(target.count) == target[...]
        else { return nil }
        return Link(project: project, info: info)
    }

    private func retire(_ link: Link, in directory: Int32) -> Bool {
        let project = link.project
        guard inspect(project, name: project.name, in: directory) == link else { return true }
        let temporary = ".agentvm-" + UUID().uuidString
        guard renameatx_np(directory, project.name, directory, temporary, UInt32(RENAME_EXCL)) == 0
        else { return false }
        if inspect(project, name: temporary, in: directory) == link, unlinkat(directory, temporary, 0) == 0 {
            return true
        }
        _ = renameatx_np(directory, temporary, directory, project.name, UInt32(RENAME_EXCL))
        return false
    }
}
