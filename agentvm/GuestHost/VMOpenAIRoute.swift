import Darwin
import Foundation
import Virtualization

@MainActor
final class VMOpenAIRoute: NSObject, @preconcurrency VZVirtioSocketListenerDelegate {
    private let listener = VZVirtioSocketListener()
    private let device: VZVirtioSocketDevice
    private let grant: GuestOpenAIRoute.Grant
    private let owner: Int32
    private let canServe: () -> Bool
    private var connections: Set<Int32> = []
    private var endpoints: [Int32: Int32] = [:]
    private var revoked = false
    private var guestOwner: Int32?

    init(device: VZVirtioSocketDevice, grant: GuestOpenAIRoute.Grant, owner: Int32, canServe: @escaping () -> Bool) {
        self.device = device
        self.grant = grant
        self.owner = owner
        self.canServe = canServe
        super.init()
        listener.delegate = self
        device.setSocketListener(listener, forPort: GuestOpenAIRoute.port)
    }

    func revoke() {
        guard !revoked else { return }
        revoked = true
        device.removeSocketListener(forPort: GuestOpenAIRoute.port)
        GuestExecWire.stop(owner)
        if let guestOwner { GuestExecWire.stop(guestOwner) }
        for connection in connections { GuestExecWire.stop(connection) }
        for endpoint in endpoints.values { GuestExecWire.stop(endpoint) }
    }

    func attachGuestOwner(_ descriptor: Int32) -> Bool {
        guard !revoked, canServe() else { return false }
        guestOwner = descriptor
        return true
    }

    func detachGuestOwner() { guestOwner = nil }

    func listener(
        _ listener: VZVirtioSocketListener, shouldAcceptNewConnection connection: VZVirtioSocketConnection,
        from socketDevice: VZVirtioSocketDevice
    ) -> Bool {
        guard !revoked, canServe(), socketDevice === device, connections.count < 4 else { return false }
        let fd = fcntl(connection.fileDescriptor, F_DUPFD_CLOEXEC, 3)
        guard fd >= 0 else { return false }
        connections.insert(fd)
        let selected = grant
        Task {
            defer {
                connections.remove(fd)
                close(fd)
                connection.close()
            }
            let endpoint = await GuestSocketIO.perform { () -> Int32? in
                guard GuestSocketIO.prepare(fd),
                    GuestSocketIO.readMessage(UUID.self, on: fd, deadline: .now + .seconds(2)) == selected.capability
                else { return nil }
                return try? VMOpenAIRouteSocket.connect(selected.socket)
            }
            guard let endpoint else { return }
            defer {
                endpoints.removeValue(forKey: fd)
                close(endpoint)
            }
            guard !revoked, canServe() else { return }
            endpoints[fd] = endpoint
            await GuestSocketIO.perform { GuestOpenAIRoute.bridge(fd, endpoint) }
        }
        return true
    }
}

enum VMOpenAIRouteSocket {
    static func isPrivateWebSocket(_ path: String) -> Bool {
        let url = URL(filePath: path)
        let folder = url.deletingLastPathComponent()
        var directory = stat()
        var entry = stat()
        return url.path == path && url.lastPathComponent == "web"
            && folder.lastPathComponent.hasPrefix("agentvm-route.")
            && folder.deletingLastPathComponent().path == "/private/tmp"
            && lstat(folder.path, &directory) == 0 && directory.st_uid == geteuid()
            && directory.st_mode & S_IFMT == S_IFDIR && directory.st_mode & 0o777 == 0o700
            && lstat(path, &entry) == 0 && entry.st_uid == geteuid() && entry.st_mode & S_IFMT == S_IFSOCK
            && entry.st_mode & 0o077 == 0
    }

    static func connect(_ path: String) throws -> Int32 {
        guard isPrivateWebSocket(path) else { throw AgentVMError("The private Codex route socket is unavailable.") }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw AgentVMError("Could not open the private Codex route socket.") }
        var success = false
        defer { if !success { close(fd) } }
        guard GuestOpenAIRoute.configure(fd) else { throw AgentVMError("Could not configure the Codex route socket.") }
        let result = try VMGuestCommandLocal.withAddress(path) { Darwin.connect(fd, $0, $1) }
        if result != 0 {
            var status: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard errno == EINPROGRESS, GuestSocketIO.ready(fd, for: POLLOUT, deadline: .now + .seconds(2)),
                getsockopt(fd, SOL_SOCKET, SO_ERROR, &status, &length) == 0, status == 0
            else { throw AgentVMError("Could not reach the private Codex route.") }
        }
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid() else {
            throw AgentVMError("The Mac Codex endpoint does not belong to the current user.")
        }
        success = true
        return fd
    }
}
