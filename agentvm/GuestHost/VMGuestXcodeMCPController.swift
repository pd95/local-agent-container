import Darwin
import Dispatch
import Foundation
import Virtualization

@MainActor
final class VMGuestXcodeMCPController {
    struct Request: Codable, Sendable {
        let vm: UUID
        let boot: UUID
        let change: GuestXcodeMCP.Change
    }

    nonisolated static let endpoint = "xcode-mcp"
    let path: String
    private let runtime: VMRuntime
    private let device: VZVirtioSocketDevice
    private let listener: any DispatchSourceRead
    private let current: () -> VMBoot?
    private let update: (GuestXcodeMCP?) -> Void
    private(set) var active = false

    init(
        runtime: VMRuntime, device: VZVirtioSocketDevice, current: @escaping () -> VMBoot?,
        update: @escaping (GuestXcodeMCP?) -> Void
    ) throws {
        let (descriptor, path) = try VMGuestCommandLocal.listen(endpoint: Self.endpoint)
        self.path = path
        self.runtime = runtime
        self.device = device
        self.current = current
        self.update = update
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

    private func accept(from listener: Int32) {
        let local = Darwin.accept(listener, nil, nil)
        guard local >= 0 else { return }
        guard !active, GuestSocketIO.prepare(local), fcntl(local, F_SETFD, FD_CLOEXEC) == 0 else {
            close(local)
            return
        }
        active = true
        Task {
            defer {
                close(local)
                active = false
            }
            let request = await GuestSocketIO.perform {
                guard VMGuestCommandLocal.verifyPeer(local) else { return nil as Request? }
                return GuestSocketIO.readMessage(Request.self, on: local, deadline: .now + .seconds(2))
            }
            guard let request else { return }
            let reply: GuestXcodeMCP.Result
            do {
                reply = try await apply(request, client: local)
            } catch {
                reply = .init(id: request.change.id, status: nil, error: error.localizedDescription)
            }
            await GuestSocketIO.perform {
                _ = GuestSocketIO.writeMessage(reply, on: local, deadline: .now + .seconds(2))
            }
        }
    }

    private func validate(_ request: Request, freshlyChecked: Bool = false) throws -> VMAdministratorKeychain.Target {
        guard request.vm == runtime.record.id, let boot = current(), request.boot == boot.id,
            boot.guestIsConnected(), let status = freshlyChecked ? boot.xcodeMCP : boot.liveXcodeMCP(),
            request.change.accepts(status)
        else { throw AgentVMError("The guest or Xcode MCP setting changed. Check status and try again.") }
        let subject = VMAdministratorKeychain.Subject(vm: runtime.record)
        return try subject.target(in: runtime.library, matching: runtime.record)
    }

    private func apply(_ request: Request, client: Int32) async throws -> GuestXcodeMCP.Result {
        let target = try validate(request)
        let change = request.change
        guard let monitor = GuestSocketIO.EndMonitor(socket: client) else {
            throw AgentVMError("The Mac client disconnected.")
        }
        let remote = try await GuestVirtioConnection.connect(
            device, port: GuestExecWire.port, until: .now + .seconds(2))
        defer { remote.socket.close() }
        let guest = remote.socket.fileDescriptor
        let ready = await GuestSocketIO.perform {
            let deadline = ContinuousClock.now + .seconds(35)
            guard GuestSocketIO.prepare(guest),
                GuestSocketIO.readMessage(GuestExecWire.Session.self, on: guest, deadline: deadline)
                    == change.expected.session,
                GuestSocketIO.writeMessage(
                    GuestExecWire.GuestRequest.changeXcodeMCP(change), on: guest, deadline: deadline)
            else { return nil as GuestXcodeMCP.Result? }
            return GuestSocketIO.readMessage(GuestXcodeMCP.Result.self, on: guest, deadline: deadline)
        }
        guard let ready, ready.id == change.id, ready.error == nil, let observed = ready.status,
            change.accepts(observed), !monitor.isClosed,
            try validate(request, freshlyChecked: true) == target
        else {
            update(nil)
            throw AgentVMError("Could not verify the active guest administrator and Xcode installation. Check status.")
        }
        if observed.permission == change.policy.permission {
            update(observed)
            return ready
        }
        guard let entry = try VMAdministratorKeychain(target: target).entry(),
            !entry.summary.inherited,
            entry.summary.matches(username: change.administrator, accountID: ready.accountID)
        else { throw AgentVMError("Save the signed-in guest administrator in Manager, then try again.") }
        let password = entry.credential.password
        update(nil)
        let reply = await GuestSocketIO.perform {
            guard GuestSocketIO.writeMessage(password, on: guest, deadline: .now + .seconds(2))
            else { return nil as GuestXcodeMCP.Result? }
            return GuestSocketIO.readMessage(GuestXcodeMCP.Result.self, on: guest, deadline: .now + .seconds(40))
        }
        guard let reply, reply.id == change.id, let boot = current(), boot.id == request.boot,
            let status = reply.status, status.isValid, status.matchesInstallation(change.expected)
        else { throw AgentVMError("Could not confirm Xcode MCP permission. Check the guest before retrying.") }
        update(status)
        guard let error = reply.error else {
            guard status.permission == change.policy.permission else {
                throw AgentVMError("Xcode reported \(status.permission.title). Check the guest before retrying.")
            }
            return reply
        }
        throw AgentVMError("\(error) Guest Xcode MCP reports \(status.summary).")
    }
}
