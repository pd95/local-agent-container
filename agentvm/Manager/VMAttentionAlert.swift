import CryptoKit
import Darwin
import Foundation
import UserNotifications

/// Notification Center is shared by all AgentVM runners, including those using other libraries.
struct VMAttentionAlert: Sendable {
    static let category = "vm-attention"
    let id: VMAttention.ID
    let library: VMLibrary
    private let legacy: Bool

    init(id: VMAttention.ID, library: VMLibrary) {
        self.id = id
        self.library = library
        legacy = false
    }

    var identifier: String {
        if legacy { return id.notificationID }
        let scope = SHA256.hash(data: Data(library.root.standardizedFileURL.path.utf8))
        return "library.\(scope.map { String(format: "%02x", $0) }.joined()).\(id.notificationID)"
    }

    var userInfo: [String: String] { ["vm": id.vm.uuidString, "library": library.root.path] }

    struct Payload: Sendable {
        let identifier: String
        let category: String
        let vm: String?
        let library: String?

        init(_ request: UNNotificationRequest) {
            identifier = request.identifier
            category = request.content.categoryIdentifier
            vm = request.content.userInfo["vm"] as? String
            library = request.content.userInfo["library"] as? String
        }
    }

    init?(_ request: Payload, fallback: VMLibrary) {
        let parts = request.identifier.split(separator: ".")
        guard request.category == Self.category, parts.count == 5 || parts.count == 7,
            let vm = UUID(uuidString: String(parts[parts.count - 4])),
            request.vm == vm.uuidString,
            let boot = UUID(uuidString: String(parts[parts.count - 3])),
            let workflow = UUID(uuidString: String(parts[parts.count - 2])),
            let reason = VMAttention.Reason(rawValue: String(parts[parts.count - 1]))
        else { return nil }
        id = .init(vm: vm, boot: boot, workflow: workflow, reason: reason)
        legacy = parts.count == 5
        if legacy {
            library = fallback
        } else {
            guard let path = request.library, path.hasPrefix("/"), !path.utf8.contains(0)
            else { return nil }
            library = VMLibrary(root: URL(filePath: path, directoryHint: .isDirectory).standardizedFileURL)
        }
        guard identifier == request.identifier else { return nil }
    }

    enum State {
        case active
        case stale
        case unknown
    }

    func state(opening: Bool = false) -> State {
        if id.reason == .names { return .stale }
        guard !legacy else { return .unknown }
        let directory = library.instance(id.vm)
        do {
            try library.requireOwnedDirectory(library.root)
            try library.requireOwnedDirectory(directory.deletingLastPathComponent())
            var info = stat()
            if lstat(directory.path, &info) != 0 {
                return errno == ENOENT ? .stale : .unknown
            }
            try library.requireOwnedDirectory(directory)
            _ = try VMFileIdentity(of: directory.appending(path: "vm.json"))
            let record = try library.read(VMRecord.self, from: directory.appending(path: "vm.json"))
            guard record.id == id.vm else { return .unknown }
            let runtime = VMRuntime(library: library, record: record)
            let runner = openLock(runtime.lock)
            guard runner >= 0 else { return .unknown }
            defer { close(runner) }
            if flock(runner, LOCK_SH | LOCK_NB) == 0 { return .stale }
            guard errno == EWOULDBLOCK else { return .unknown }
            let snapshot = openLock(runtime.stateLock)
            guard snapshot >= 0 else { return .unknown }
            defer { close(snapshot) }
            guard flock(snapshot, LOCK_SH | LOCK_NB) == 0 else { return .unknown }
            _ = try VMFileIdentity(of: runtime.statusFile)
            let boot = try library.read(VMBoot.self, from: runtime.statusFile)
            guard boot.id == id.boot else { return .stale }
            try library.requireOwnedDirectory(runtime.session(boot.id))
            let session = openLock(runtime.session(boot.id).appending(path: "session.lock"))
            guard session >= 0 else { return .unknown }
            defer { close(session) }
            guard flock(session, LOCK_SH | LOCK_NB) == -1, errno == EWOULDBLOCK else { return .unknown }
            guard boot.attention(for: id.vm).contains(where: { $0.actionable && $0.id == id }) else { return .stale }
            if opening { try Data().write(to: runtime.attentionFile(id), options: .atomic) }
            return .active
        } catch {
            return .unknown
        }
    }

    private func openLock(_ url: URL) -> Int32 {
        let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return -1 }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid() else {
            close(descriptor)
            return -1
        }
        return descriptor
    }
}
