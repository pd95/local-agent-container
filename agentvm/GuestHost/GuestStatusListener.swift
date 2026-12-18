import Darwin
import Foundation
import Virtualization

// Virtualization dispatches the delegate on the VM's main queue.
@MainActor
final class GuestStatusListener: NSObject, @preconcurrency VZVirtioSocketListenerDelegate {
    private let listener = VZVirtioSocketListener()
    private let onContact: () -> Void
    private var activeConnection: VZVirtioSocketConnection?

    init(device: VZVirtioSocketDevice, onContact: @escaping () -> Void) {
        self.onContact = onContact
        super.init()
        listener.delegate = self
        device.setSocketListener(listener, forPort: GuestStatusWire.port)
    }

    func listener(
        _ listener: VZVirtioSocketListener,
        shouldAcceptNewConnection connection: VZVirtioSocketConnection,
        from socketDevice: VZVirtioSocketDevice
    ) -> Bool {
        guard activeConnection == nil else { return false }
        let descriptor = fcntl(connection.fileDescriptor, F_DUPFD_CLOEXEC, 3)
        guard descriptor >= 0 else { return false }
        activeConnection = connection
        Task {
            defer {
                activeConnection?.close()
                activeConnection = nil
            }
            let verified = await GuestStatusWire.withSocketIO {
                defer { close(descriptor) }
                return GuestStatusWire.checkGuest(on: descriptor)
            }
            if verified { onContact() }
        }
        return true
    }
}
