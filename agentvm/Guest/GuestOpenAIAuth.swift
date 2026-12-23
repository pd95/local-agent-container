import Darwin
import Dispatch
import Foundation

@MainActor
final class GuestOpenAIAuth {
    struct Request: Codable, Equatable, Sendable {
        let registration: UUID
        let instance: UUID
    }

    nonisolated static let legacyArgument = "--legacy-environment"
    private let grant: GuestOpenAIRoute.SharedGrant
    private let owner: GuestSocketIO.EndMonitor
    private let listener: any DispatchSourceRead
    private var clients = Set<Int32>()
    private var stopped = false

    init(path: String, grant: GuestOpenAIRoute.SharedGrant, owner: GuestSocketIO.EndMonitor) throws {
        self.grant = grant
        self.owner = owner
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Self.unavailable }
        var keep = false
        defer { if !keep { close(fd) } }
        guard GuestOpenAIRoute.configure(fd), Self.address(path, { bind(fd, $0, $1) }) == 0,
            chmod(path, 0o600) == 0, Darwin.listen(fd, 8) == 0
        else { throw Self.unavailable }
        let listener = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        self.listener = listener
        listener.setCancelHandler { close(fd) }
        listener.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.accept(fd) } }
        keep = true
        listener.resume()
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        listener.cancel()
        for client in clients { GuestExecWire.stop(client) }
    }

    private func accept(_ listener: Int32) {
        let client = Darwin.accept(listener, nil, nil)
        guard client >= 0 else { return }
        guard !stopped, !owner.isClosed, clients.count < 8, GuestOpenAIRoute.configure(client), Self.sameUser(client)
        else {
            close(client)
            return
        }
        clients.insert(client)
        Task {
            defer {
                clients.remove(client)
                close(client)
            }
            let request = await GuestSocketIO.perform {
                GuestSocketIO.readMessage(Request.self, on: client, deadline: .now + .seconds(1))
            }
            let expected = Request(registration: grant.registration, instance: grant.instance)
            guard !stopped, !owner.isClosed, request == expected else { return }
            let token = grant.capability
            await GuestSocketIO.perform {
                _ = GuestSocketIO.writeMessage(token, on: client, deadline: .now + .seconds(1))
            }
        }
    }

    nonisolated static func run(_ arguments: ArraySlice<String>) -> Int32 {
        let token: UUID?
        if arguments.elementsEqual([legacyArgument]) {
            token = ProcessInfo.processInfo.environment["AGENTVM_CODEX_CAPABILITY"].flatMap(UUID.init(uuidString:))
        } else {
            token = credential(arguments)
        }
        guard let token else {
            FileHandle.standardError.write(Data("AgentVM-Guest: No active ChatGPT connection for this profile.\n".utf8))
            return EXIT_FAILURE
        }
        print(token.uuidString)
        return EXIT_SUCCESS
    }

    nonisolated private static func credential(_ arguments: ArraySlice<String>) -> UUID? {
        guard arguments.count == 3, let path = arguments.first,
            let registration = UUID(uuidString: arguments.dropFirst().first ?? ""),
            let instance = UUID(uuidString: arguments.last ?? ""), privateSocket(path)
        else { return nil }
        let client = socket(AF_UNIX, SOCK_STREAM, 0)
        guard client >= 0 else { return nil }
        defer { close(client) }
        let deadline = ContinuousClock.now + .seconds(2)
        guard GuestOpenAIRoute.configure(client), connect(client, path: path, deadline: deadline), sameUser(client),
            GuestSocketIO.writeMessage(
                Request(registration: registration, instance: instance), on: client, deadline: deadline)
        else { return nil }
        return GuestSocketIO.readMessage(UUID.self, on: client, deadline: deadline)
    }

    nonisolated static func connect(_ fd: Int32, path: String, deadline: ContinuousClock.Instant) -> Bool {
        connectionStatus(fd, path: path, deadline: deadline) == 0
    }

    nonisolated static func connectionStatus(_ fd: Int32, path: String, deadline: ContinuousClock.Instant) -> Int32 {
        guard let result = address(path, { Darwin.connect(fd, $0, $1) }) else { return ENAMETOOLONG }
        if result == 0 { return 0 }
        guard errno == EINPROGRESS else { return errno }
        guard GuestSocketIO.ready(fd, for: POLLOUT, deadline: deadline) else { return ETIMEDOUT }
        var status: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        return getsockopt(fd, SOL_SOCKET, SO_ERROR, &status, &size) == 0 ? status : errno
    }

    nonisolated static func sameUser(_ descriptor: Int32) -> Bool {
        var user: uid_t = 0
        var group: gid_t = 0
        return getpeereid(descriptor, &user, &group) == 0 && user == geteuid()
    }

    nonisolated static func privateSocket(_ path: String) -> Bool {
        let folder = URL(filePath: path).deletingLastPathComponent()
        var directory = stat()
        var entry = stat()
        return lstat(folder.path, &directory) == 0 && directory.st_uid == geteuid()
            && directory.st_mode & S_IFMT == S_IFDIR && directory.st_mode & 0o777 == 0o700
            && lstat(path, &entry) == 0 && entry.st_uid == geteuid() && entry.st_mode & S_IFMT == S_IFSOCK
    }

    nonisolated private static func address<T>(
        _ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T
    ) -> T? {
        var address = sockaddr_un()
        let bytes = path.utf8CString
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        let size = MemoryLayout<sockaddr_un>.size
        address.sun_len = UInt8(size)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes.map { UInt8(bitPattern: $0) }) }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(size)) }
        }
    }

    private static var unavailable: GuestDeveloperToolsError {
        GuestDeveloperToolsError("Could not create the private Codex authorization socket.")
    }
}
