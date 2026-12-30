import Darwin
import Dispatch
import Foundation
import Virtualization

@MainActor
final class VMGuestUpdateController: NSObject, @preconcurrency VZVirtioSocketListenerDelegate {
    struct Approval: Codable, Sendable {
        enum Action: Codable, Sendable {
            case update(GuestUpdate.Request)
            case addShare(VMShareRequest)
            case editQueue(
                boot: UUID, session: GuestShutdown.Session, edit: GuestInstallationQueue.Edit, revision: UUID)
            case inventory(boot: UUID, session: GuestShutdown.Session, check: UUID? = nil)
            case updates(
                boot: UUID, session: GuestShutdown.Session, check: UUID, revision: UUID, updates: [GuestSoftwareUpdate])
        }

        let vm: UUID
        let action: Action
    }

    nonisolated static let endpoint = "guest-update"
    nonisolated static let maximumBytes = 16 * 1024
    let path: String
    private let local: any DispatchSourceRead
    private let listener = VZVirtioSocketListener()
    private let device: VZVirtioSocketDevice
    private let authorize: (Approval) -> Bool
    private let addShare: (UUID, VMShareRequest) -> VMShareReply
    private let claim: (GuestUpdate.Claim) -> Bool

    init(
        device: VZVirtioSocketDevice, authorize: @escaping (Approval) -> Bool,
        addShare: @escaping (UUID, VMShareRequest) -> VMShareReply,
        claim: @escaping (GuestUpdate.Claim) -> Bool
    ) throws {
        self.device = device
        self.authorize = authorize
        self.addShare = addShare
        self.claim = claim
        let (descriptor, path) = try VMGuestCommandLocal.listen(endpoint: Self.endpoint)
        self.path = path
        local = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: .main)
        super.init()
        local.setCancelHandler {
            close(descriptor)
            unlink(path)
            rmdir(URL(fileURLWithPath: path).deletingLastPathComponent().path)
        }
        local.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.accept(from: descriptor) }
        }
        local.resume()
        listener.delegate = self
        device.setSocketListener(listener, forPort: GuestUpdate.port)
    }

    deinit { local.cancel() }

    private func accept(from listener: Int32) {
        let descriptor = Darwin.accept(listener, nil, nil)
        guard descriptor >= 0 else { return }
        guard GuestSocketIO.prepare(descriptor), fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 else {
            close(descriptor)
            return
        }
        Task {
            defer { close(descriptor) }
            let deadline = ContinuousClock.now + .seconds(3)
            let approval = await GuestSocketIO.perform {
                guard VMGuestCommandLocal.verifyPeer(descriptor) else { return nil as Approval? }
                return GuestSocketIO.readMessage(
                    Approval.self, on: descriptor, deadline: deadline, limit: Self.maximumBytes)
            }
            guard let approval, .now < deadline else { return }
            if case .addShare(let request) = approval.action {
                let reply = addShare(approval.vm, request)
                await GuestSocketIO.perform {
                    _ = GuestSocketIO.writeMessage(reply, on: descriptor, deadline: deadline)
                }
                return
            }
            let accepted = authorize(approval)
            await GuestSocketIO.perform {
                _ = GuestSocketIO.writeMessage(accepted, on: descriptor, deadline: deadline)
            }
        }
    }

    func listener(
        _ listener: VZVirtioSocketListener, shouldAcceptNewConnection incoming: VZVirtioSocketConnection,
        from socketDevice: VZVirtioSocketDevice
    ) -> Bool {
        guard socketDevice === device else { return false }
        let descriptor = fcntl(incoming.fileDescriptor, F_DUPFD_CLOEXEC, 3)
        guard descriptor >= 0 else { return false }
        Task {
            defer {
                close(descriptor)
                incoming.close()
            }
            let deadline = ContinuousClock.now + .seconds(2)
            let request = await GuestSocketIO.perform {
                guard GuestSocketIO.prepare(descriptor) else { return nil as GuestUpdate.Claim? }
                return GuestSocketIO.readMessage(GuestUpdate.Claim.self, on: descriptor, deadline: deadline)
            }
            guard let request, .now < deadline, claim(request) else { return }
            await GuestSocketIO.perform {
                _ = GuestSocketIO.writeMessage(request.id, on: descriptor, deadline: deadline)
            }
        }
        return true
    }
}
