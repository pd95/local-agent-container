import Darwin
import Foundation
import Virtualization

@MainActor
final class GuestCLTAuthorizationListener: NSObject, @preconcurrency VZVirtioSocketListenerDelegate {
    private let device: VZVirtioSocketDevice
    private let listener = VZVirtioSocketListener()
    private let isCurrent: () -> Bool
    private let expires = ContinuousClock.now + .seconds(90)
    private var grant: GuestCLTAuthorization.Grant?
    private var connection: VZVirtioSocketConnection?
    private var descriptor: Int32?
    private var expiry: Task<Void, Never>?

    init(device: VZVirtioSocketDevice, grant: GuestCLTAuthorization.Grant, isCurrent: @escaping () -> Bool) {
        self.device = device
        self.grant = grant
        self.isCurrent = isCurrent
        super.init()
        listener.delegate = self
        device.setSocketListener(listener, forPort: GuestCLTAuthorization.port)
        expiry = Task { [weak self] in
            do { try await Task.sleep(until: self?.expires ?? .now, clock: .continuous) } catch { return }
            self?.invalidate()
        }
    }

    func invalidate() {
        grant = nil
        expiry?.cancel()
        expiry = nil
        device.removeSocketListener(forPort: GuestCLTAuthorization.port)
        if let descriptor { _ = shutdown(descriptor, SHUT_RDWR) }
        connection?.close()
        connection = nil
    }

    func listener(
        _ listener: VZVirtioSocketListener, shouldAcceptNewConnection incoming: VZVirtioSocketConnection,
        from socketDevice: VZVirtioSocketDevice
    ) -> Bool {
        guard grant != nil, connection == nil, socketDevice === device, .now < expires, isCurrent()
        else { return false }
        let descriptor = fcntl(incoming.fileDescriptor, F_DUPFD_CLOEXEC, 3)
        guard descriptor >= 0 else { return false }
        self.descriptor = descriptor
        connection = incoming
        Task {
            defer {
                close(descriptor)
                self.descriptor = nil
                connection?.close()
                connection = nil
            }
            let deadline = min(expires, ContinuousClock.now + .seconds(2))
            let request = await GuestSocketIO.perform {
                guard GuestSocketIO.prepare(descriptor) else { return nil as GuestCLTAuthorization.Request? }
                return GuestCLTAuthorization.readRequest(on: descriptor, deadline: deadline)
            }
            guard let password = takePassword(for: request) else { return }
            await GuestSocketIO.perform {
                GuestCLTAuthorization.sendPassword(password, on: descriptor, deadline: deadline)
            }
        }
        return true
    }

    private func takePassword(for request: GuestCLTAuthorization.Request?) -> String? {
        guard let grant, let request, grant.request.accepts(request), .now < expires, isCurrent() else { return nil }
        self.grant = nil
        device.removeSocketListener(forPort: GuestCLTAuthorization.port)
        return grant.password
    }
}
