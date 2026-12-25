import Darwin
import Foundation
import Security
import Virtualization

enum VMGuestCommandReadiness: String, Codable, Sendable {
    case waiting, ready, unsupported, revoked

    static let recovery =
        "Guest command access ended. Shut down and start the VM with Guest Commands enabled (--allow-exec)."

    var title: String {
        switch self {
        case .waiting: "Waiting for Guest"
        case .ready: "Ready"
        case .unsupported: "Unavailable"
        case .revoked: "Ended for this run"
        }
    }
}

enum VMGuestCommandLocal {
    enum ConnectionFailure: LocalizedError {
        case unanswered

        var errorDescription: String? { "The selected VM’s command service did not respond." }
    }

    struct Selection: Codable, Equatable, Sendable {
        let version: Int
        let vm: UUID
        let boot: UUID
        var openAIRoute: GuestOpenAIRoute.Grant?
        var sharedOpenAIRegistration: UUID?
        var foregroundOpenAIModel: String?
        #if DEBUG
            var openAIRouteProof: UUID?
        #endif

        func matches(_ expected: Self) -> Bool {
            version == expected.version && vm == expected.vm && boot == expected.boot
        }
    }

    enum Reply: String, Codable, Sendable {
        case ready, waiting, unsupported, revoked, wrongVM, busy, relayUnavailable
    }

    static func connect(path: String, selecting selection: Selection, deadline: ContinuousClock.Instant) throws
        -> (Int32, Reply)
    {
        let peer = try connectPeer(path: path, endpoint: "exec", deadline: deadline)
        guard GuestSocketIO.writeMessage(selection, on: peer, deadline: deadline),
            let reply = GuestSocketIO.readMessage(Reply.self, on: peer, deadline: deadline)
        else {
            close(peer)
            throw ConnectionFailure.unanswered
        }
        return (peer, reply)
    }

    static func connectPeer(path: String, endpoint: String, deadline: ContinuousClock.Instant) throws -> Int32 {
        let folder = URL(fileURLWithPath: path).deletingLastPathComponent()
        var directory = stat()
        var listener = stat()
        guard folder.deletingLastPathComponent().path == "/private/tmp",
            folder.lastPathComponent.hasPrefix("agentvm-command."),
            URL(fileURLWithPath: path).lastPathComponent == endpoint,
            lstat(folder.path, &directory) == 0, directory.st_uid == geteuid(),
            directory.st_mode & S_IFMT == S_IFDIR, directory.st_mode & 0o777 == 0o700,
            lstat(path, &listener) == 0, listener.st_uid == geteuid(),
            listener.st_mode & S_IFMT == S_IFSOCK, listener.st_mode & 0o777 == 0o600
        else { throw AgentVMError("The selected VM’s command socket is unavailable.") }
        let peer = try makeSocket()
        do {
            let result = try withAddress(path) { Darwin.connect(peer, $0, $1) }
            if result != 0 {
                var status: Int32 = 0
                var length = socklen_t(MemoryLayout<Int32>.size)
                guard errno == EINPROGRESS, GuestSocketIO.ready(peer, for: POLLOUT, deadline: deadline),
                    getsockopt(peer, SOL_SOCKET, SO_ERROR, &status, &length) == 0, status == 0
                else { throw AgentVMError("Could not connect to the selected VM’s runner.") }
            }
            guard verifyPeer(peer) else {
                throw AgentVMError("Could not verify the selected VM’s runner. Restart it with this AgentVM build.")
            }
            return peer
        } catch {
            close(peer)
            throw error
        }
    }

    static func listen(endpoint: String = "exec") throws -> (Int32, String) {
        var template = Array("/private/tmp/agentvm-command.XXXXXXXX".utf8CString)
        guard mkdtemp(&template) != nil else {
            throw AgentVMError("Could not create the private guest command directory.")
        }
        let folder = String(decoding: template.dropLast().map { UInt8(bitPattern: $0) }, as: UTF8.self)
        let path = folder + "/" + endpoint
        do {
            let descriptor = try makeSocket()
            let bound = try withAddress(path) { bind(descriptor, $0, $1) }
            guard bound == 0, chmod(path, 0o600) == 0, Darwin.listen(descriptor, 4) == 0 else {
                close(descriptor)
                throw AgentVMError("Could not publish the guest command socket.")
            }
            return (descriptor, path)
        } catch {
            unlink(path)
            rmdir(folder)
            throw error
        }
    }

    private static func makeSocket() throws -> Int32 {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw AgentVMError("Could not open a local guest command socket.") }
        guard GuestSocketIO.prepare(descriptor), fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 else {
            close(descriptor)
            throw AgentVMError("Could not configure the local guest command socket.")
        }
        return descriptor
    }

    static func withAddress<T>(
        _ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T
    ) throws -> T {
        var address = sockaddr_un()
        let bytes = path.utf8CString
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            throw AgentVMError("The VM command socket path is too long.")
        }
        let size = MemoryLayout<sockaddr_un>.size
        address.sun_len = UInt8(size)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: bytes.map { UInt8(bitPattern: $0) })
        }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(size)) }
        }
    }

    static func verifyPeer(_ descriptor: Int32) -> Bool {
        var uid: uid_t = 0
        var gid: gid_t = 0
        var token = audit_token_t()
        var size = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getpeereid(descriptor, &uid, &gid) == 0, uid == geteuid(),
            getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0,
            size == MemoryLayout<audit_token_t>.size
        else { return false }
        let identity = withUnsafeBytes(of: token) { Data($0) }
        let flags = SecCSFlags()
        var selfCode: SecCode?
        var peer: SecCode?
        var selfStatic: SecStaticCode?
        var peerStatic: SecStaticCode?
        var requirement: SecRequirement?
        guard SecCodeCopySelf(flags, &selfCode) == errSecSuccess, let selfCode,
            SecCodeCopyStaticCode(selfCode, flags, &selfStatic) == errSecSuccess, let selfStatic,
            SecCodeCopyDesignatedRequirement(selfStatic, flags, &requirement) == errSecSuccess, let requirement,
            SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: identity] as CFDictionary, flags, &peer)
                == errSecSuccess, let peer, SecCodeCheckValidity(peer, flags, requirement) == errSecSuccess,
            SecCodeCopyStaticCode(peer, flags, &peerStatic) == errSecSuccess, let peerStatic,
            let expected = signingHash(selfStatic)
        else { return false }
        return signingHash(peerStatic) == expected
    }

    private static func signingHash(_ code: SecStaticCode) -> Data? {
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(), &information) == errSecSuccess,
            let dictionary = information as? [String: Any]
        else { return nil }
        return dictionary[kSecCodeInfoUnique as String] as? Data
    }
}

struct VMGuestCommandSession {
    private(set) var pinned: GuestExecWire.Session?
    private var lastContact: SuspendingClock.Instant?
    private var missedCapabilityReplies = 0
    private(set) var readiness: VMGuestCommandReadiness = .waiting
    var requiredSession: GuestExecWire.Session?

    mutating func observe(_ contact: GuestStatusWire.Contact, at now: SuspendingClock.Instant) {
        guard readiness != .revoked, contact.checkedExec else { return }
        if let requiredSession, contact.exec?.session != requiredSession {
            revoke()
            return
        }
        expire(at: now)
        guard readiness != .revoked else { return }
        guard let capability = contact.exec else {
            if pinned == nil, readiness != .unsupported {
                missedCapabilityReplies += 1
                if missedCapabilityReplies >= 3 { readiness = .unsupported }
            }
            return
        }
        missedCapabilityReplies = 0
        guard let session = capability.session else {
            if pinned == nil { readiness = .waiting } else { revoke() }
            return
        }
        guard session.version == GuestExecWire.version, session.effectiveUser != 0 else {
            if pinned == nil { readiness = .unsupported } else { revoke() }
            return
        }
        guard pinned == nil || pinned == session else {
            revoke()
            return
        }
        pinned = session
        requiredSession = nil
        lastContact = now
        readiness = .ready
    }

    mutating func expire(at now: SuspendingClock.Instant) {
        // Setup and system polls can alternate with exec polls. Allow several misses while awake.
        if let lastContact, lastContact.duration(to: now) >= .seconds(24) { revoke() }
    }

    mutating func revoke() { readiness = .revoked }
}

@MainActor
final class VMGuestCommandSocket {
    let path: String
    private let listener: any DispatchSourceRead
    private let device: VZVirtioSocketDevice
    private let selection: VMGuestCommandLocal.Selection
    private let canServe: () -> Bool
    private var clients: [Int32: RelayState] = [:]
    private var session = VMGuestCommandSession()
    var readiness: VMGuestCommandReadiness { session.readiness }
    var pinnedGuest: GuestExecWire.Session? { session.pinned }
    var requiredSession: GuestExecWire.Session? {
        get { session.requiredSession }
        set { session.requiredSession = newValue }
    }
    var canOpenAIRoute: (() -> Bool)?
    private var openAIRoute: VMOpenAIRoute?
    var hasOpenAIRoute: Bool { openAIRoute != nil }
    var hasActiveWork: Bool { !clients.isEmpty || hasOpenAIRoute }
    #if DEBUG
        var canOpenAIRouteProof: (() -> Bool)?
        private var openAIRouteProof: VMOpenAIRouteProof?
    #endif

    init(device: VZVirtioSocketDevice, vm: UUID, boot: UUID, canServe: @escaping () -> Bool) throws {
        let (descriptor, path) = try VMGuestCommandLocal.listen()
        self.path = path
        self.device = device
        self.canServe = canServe
        selection = .init(version: GuestExecWire.version, vm: vm, boot: boot)
        listener = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: .main)
        listener.setCancelHandler {
            close(descriptor)
            unlink(path)
            rmdir(URL(fileURLWithPath: path).deletingLastPathComponent().path)
        }
        listener.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.accept(from: descriptor) }
        }
        listener.resume()
    }

    deinit { listener.cancel() }

    func observe(_ contact: GuestStatusWire.Contact) {
        guard readiness != .revoked else { return }
        session.observe(contact, at: .now)
        if readiness == .revoked { closeClients() }
    }

    func expire() {
        guard readiness != .revoked else { return }
        session.expire(at: .now)
        if readiness == .revoked { closeClients() }
    }

    func revoke() {
        guard readiness != .revoked else { return }
        session.revoke()
        closeClients()
    }

    private func closeClients() {
        revokeOpenAIRoute()
        #if DEBUG
            revokeOpenAIRouteProof()
        #endif
        for (descriptor, state) in clients {
            state.stop()
            GuestExecWire.stop(descriptor)
        }
    }

    private func accept(from listener: Int32) {
        let local = Darwin.accept(listener, nil, nil)
        guard local >= 0 else { return }
        guard clients.count < 5, GuestSocketIO.prepare(local), fcntl(local, F_SETFD, FD_CLOEXEC) == 0 else {
            close(local)
            return
        }
        let state = RelayState()
        clients[local] = state
        Task {
            defer {
                clients.removeValue(forKey: local)
                close(local)
            }
            let requested = await GuestSocketIO.perform {
                guard VMGuestCommandLocal.verifyPeer(local) else { return nil as VMGuestCommandLocal.Selection? }
                return GuestSocketIO.readMessage(
                    VMGuestCommandLocal.Selection.self, on: local, deadline: .now + .seconds(2))
            }
            guard let requested else { return }
            guard requested.matches(selection) else {
                await reply(.wrongVM, to: local)
                return
            }
            expire()
            guard canServe(), readiness != .revoked else {
                await reply(.revoked, to: local)
                return
            }
            guard readiness == .ready, let pinned = session.pinned else {
                await reply(readiness == .unsupported ? .unsupported : .waiting, to: local)
                return
            }
            if let grant = requested.openAIRoute {
                await serveOpenAIRoute(
                    grant, registration: requested.sharedOpenAIRegistration, model: requested.foregroundOpenAIModel,
                    local: local, state: state, pinned: pinned)
                return
            }
            #if DEBUG
                if let grant = requested.openAIRouteProof {
                    await serveOpenAIRouteProof(grant, local: local, state: state, pinned: pinned)
                    return
                }
            #endif
            guard
                let remote = try? await GuestVirtioConnection.connect(
                    device, port: GuestExecWire.port, until: .now + .seconds(2))
            else {
                await reply(.waiting, to: local)
                return
            }
            defer { remote.socket.close() }
            let guest = remote.socket.fileDescriptor
            let observed = await GuestSocketIO.perform {
                guard GuestSocketIO.prepare(guest) else { return nil as GuestExecWire.Session? }
                return GuestSocketIO.readMessage(GuestExecWire.Session.self, on: guest, deadline: .now + .seconds(2))
            }
            guard canServe(), readiness == .ready else {
                await reply(.revoked, to: local)
                return
            }
            guard observed == pinned else {
                await reply(.waiting, to: local)
                return
            }
            guard let clientEnd = GuestSocketIO.EndMonitor(socket: local) else { return }
            guard
                let lifetime = try? await GuestVirtioConnection.connect(
                    device, port: GuestExecWire.port, until: .now + .seconds(2))
            else {
                await reply(.waiting, to: local)
                return
            }
            let control = lifetime.socket.fileDescriptor
            defer {
                // The idle socket can deliver cancellation even when the data socket has no remaining credit.
                var cancel: UInt8 = 1
                _ = send(control, &cancel, 1, MSG_DONTWAIT)
                lifetime.socket.close()
            }
            let prepared = await GuestSocketIO.perform {
                let id = UUID()
                let deadline = ContinuousClock.now + .seconds(3)
                return GuestSocketIO.prepare(control)
                    && GuestSocketIO.readMessage(GuestExecWire.Session.self, on: control, deadline: deadline) == pinned
                    && !state.stopped && !clientEnd.isClosed
                    && GuestSocketIO.writeMessage(GuestExecWire.GuestRequest.data(id), on: guest, deadline: deadline)
                    && GuestSocketIO.readMessage(Bool.self, on: guest, deadline: deadline) == true
                    && !state.stopped && !clientEnd.isClosed
                    && GuestSocketIO.writeMessage(
                        GuestExecWire.GuestRequest.lifetime(id), on: control, deadline: deadline)
                    && GuestSocketIO.readMessage(Bool.self, on: control, deadline: deadline) == true
            }
            guard canServe(), readiness == .ready else {
                await reply(.revoked, to: local)
                return
            }
            guard prepared else {
                await reply(.waiting, to: local)
                return
            }
            await GuestSocketIO.perform {
                if GuestSocketIO.writeMessage(
                    VMGuestCommandLocal.Reply.ready, on: local, deadline: .now + .seconds(2))
                {
                    Self.bridge(local, guest, clientEnd: clientEnd, state: state)
                }
            }
        }
    }

    func revokeOpenAIRoute() {
        openAIRoute?.revoke()
        openAIRoute = nil
    }

    private func serveOpenAIRoute(
        _ grant: GuestOpenAIRoute.Grant, registration: UUID?, model: String?, local: Int32, state: RelayState,
        pinned: GuestExecWire.Session
    ) async {
        let version = pinned.openAIRouteVersion
        let supported =
            model == nil
            ? GuestOpenAIRoute.supportsShared(version: version)
            : version == GuestOpenAIRoute.foregroundVersion
        guard let registration, supported else {
            await reply(.unsupported, to: local)
            return
        }
        guard canOpenAIRoute?() == true, VMOpenAIRouteSocket.isPrivateWebSocket(grant.socket) else {
            await reply(.relayUnavailable, to: local)
            return
        }
        guard openAIRoute == nil else {
            await reply(.busy, to: local)
            return
        }
        guard let ownerEnd = GuestSocketIO.EndMonitor(socket: local), !ownerEnd.isClosed else { return }
        let route = VMOpenAIRoute(device: device, grant: grant, owner: local) { [weak self] in
            guard let self else { return false }
            return canServe() && canOpenAIRoute?() == true && readiness == .ready
                && session.pinned == pinned && !state.stopped && !ownerEnd.isClosed
        }
        openAIRoute = route
        defer {
            route.revoke()
            if openAIRoute === route { openAIRoute = nil }
        }
        let activation = GuestOpenAIRoute.SharedGrant(
            registration: registration, capability: grant.capability, instance: UUID(), foregroundModel: model)
        await serveGuestOpenAIRoute(activation, route: route, local: local, pinned: pinned, ownerEnd: ownerEnd)
    }

    private func serveGuestOpenAIRoute(
        _ grant: GuestOpenAIRoute.SharedGrant, route: VMOpenAIRoute, local: Int32, pinned: GuestExecWire.Session,
        ownerEnd: GuestSocketIO.EndMonitor
    ) async {
        guard
            let remote = try? await GuestVirtioConnection.connect(
                device, port: GuestExecWire.port, until: .now + .seconds(2))
        else {
            await reply(.waiting, to: local)
            return
        }
        defer { remote.socket.close() }
        let guest = remote.socket.fileDescriptor
        guard GuestSocketIO.prepare(guest), route.attachGuestOwner(guest) else { return }
        defer { route.detachGuestOwner() }
        let watchOwner = Task {
            while !ownerEnd.isClosed {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
            route.revoke()
        }
        defer { watchOwner.cancel() }
        await GuestSocketIO.perform {
            let deadline = ContinuousClock.now + .seconds(2)
            guard GuestSocketIO.readMessage(GuestExecWire.Session.self, on: guest, deadline: deadline) == pinned,
                !ownerEnd.isClosed,
                GuestSocketIO.writeMessage(VMGuestCommandLocal.Reply.ready, on: local, deadline: deadline),
                GuestSocketIO.writeMessage(
                    GuestExecWire.GuestRequest.openAIRoute(grant), on: guest, deadline: deadline),
                let result = GuestSocketIO.readMessage(
                    GuestOpenAIRoute.SharedReply.self, on: guest, deadline: .now + .seconds(30)),
                GuestSocketIO.writeMessage(result, on: local, deadline: .now + .seconds(2))
            else { return }
            switch result {
            case .ready where grant.foregroundModel == nil: break
            case .foregroundReady where grant.foregroundModel != nil: break
            default: return
            }
            // The guest closes this socket on local stop, logout or server exit.
            _ = GuestSocketIO.read(count: 1, on: guest) { !ownerEnd.isClosed }
        }
    }

    #if DEBUG
        func revokeOpenAIRouteProof() {
            openAIRouteProof?.revoke()
            openAIRouteProof = nil
        }

        private func serveOpenAIRouteProof(
            _ grant: UUID, local: Int32, state: RelayState, pinned: GuestExecWire.Session
        ) async {
            guard canOpenAIRouteProof?() == true else {
                await reply(.revoked, to: local)
                return
            }
            guard openAIRouteProof == nil else {
                await reply(.busy, to: local)
                return
            }
            let route = VMOpenAIRouteProof(device: device, grant: grant, owner: local) { [weak self] in
                guard let self else { return false }
                return canServe() && canOpenAIRouteProof?() == true && readiness == .ready
                    && session.pinned == pinned && !state.stopped
            }
            openAIRouteProof = route
            defer {
                route.revoke()
                if openAIRouteProof === route { openAIRouteProof = nil }
            }
            await GuestSocketIO.perform {
                guard
                    GuestSocketIO.writeMessage(
                        VMGuestCommandLocal.Reply.ready, on: local, deadline: .now + .seconds(2))
                else { return }
                _ = GuestSocketIO.read(count: 1, on: local) { !state.stopped }
            }
        }
    #endif

    private func reply(_ reply: VMGuestCommandLocal.Reply, to descriptor: Int32) async {
        _ = await GuestSocketIO.perform {
            GuestSocketIO.writeMessage(reply, on: descriptor, deadline: .now + .seconds(1))
        }
    }

    nonisolated private static func bridge(
        _ local: Int32, _ guest: Int32, clientEnd: GuestSocketIO.EndMonitor, state: RelayState
    ) {
        let isOpen: @Sendable () -> Bool = { !state.stopped && !clientEnd.isClosed }
        let otherDirection = DispatchGroup()
        otherDirection.enter()
        Thread.detachNewThread {
            defer { otherDirection.leave() }
            if pump(local, to: guest, whileOpen: isOpen) || !isOpen() {
                state.stop()
                GuestExecWire.stop(guest)
            }
        }
        _ = pump(guest, to: local, whileOpen: isOpen)
        state.stop()
        GuestExecWire.stop(local)
        GuestExecWire.stop(guest)
        otherDirection.wait()
    }

    // Return true on source EOF or error. A guest that stops accepting input
    // may still have output and an exit status for the opposite pump to deliver.
    nonisolated private static func pump(_ source: Int32, to destination: Int32, whileOpen isOpen: () -> Bool) -> Bool {
        var event = pollfd(fd: source, events: Int16(POLLIN), revents: 0)
        var data = [UInt8](repeating: 0, count: GuestExecWire.chunkSize)
        while isOpen() {
            let ready = poll(&event, 1, 100)
            if ready == 0 { continue }
            if ready < 0 {
                if errno == EINTR { continue }
                return true
            }
            let count = data.withUnsafeMutableBytes { recv(source, $0.baseAddress, $0.count, 0) }
            if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard count > 0 else { return true }
            guard GuestSocketIO.write(Array(data.prefix(count)), on: destination, whileOpen: isOpen) else {
                return false
            }
        }
        return false
    }

    private final class RelayState: @unchecked Sendable {
        private let lock = NSLock()
        private var ended = false

        var stopped: Bool { lock.withLock { ended } }

        func stop() { lock.withLock { ended = true } }
    }
}
