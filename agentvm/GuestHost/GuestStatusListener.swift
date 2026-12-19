import Darwin
import Foundation
import Virtualization

// Virtualization dispatches the delegate on the VM's main queue.
@MainActor
final class GuestStatusListener: NSObject, @preconcurrency VZVirtioSocketListenerDelegate {
    private let listener = VZVirtioSocketListener()
    private let onContact: (GuestStatusWire.Contact) -> Void
    private var requestsDetails: Bool
    private let developerToolsID: UUID?
    private var activeConnection: VZVirtioSocketConnection?

    init(
        device: VZVirtioSocketDevice, requestsDetails: Bool, developerToolsID: UUID? = nil,
        onContact: @escaping (GuestStatusWire.Contact) -> Void
    ) {
        self.onContact = onContact
        self.requestsDetails = requestsDetails
        self.developerToolsID = developerToolsID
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
        let request = requestsDetails
        let jobID = developerToolsID
        Task {
            defer {
                activeConnection?.close()
                activeConnection = nil
            }
            let verified = await GuestSocketIO.perform {
                defer { close(descriptor) }
                return GuestStatusWire.checkGuest(on: descriptor, requestDetails: request, developerToolsID: jobID)
            }
            if let verified {
                requestsDetails = false
                onContact(verified)
            }
        }
        return true
    }
}
