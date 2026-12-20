import Darwin
import Foundation
import Virtualization

// Virtualization dispatches the delegate on the VM's main queue.
@MainActor
final class GuestStatusListener: NSObject, @preconcurrency VZVirtioSocketListenerDelegate {
    private let listener = VZVirtioSocketListener()
    private let onContact: (GuestStatusWire.Contact) -> Void
    private let setupPlan: () -> GuestSetupPlan?
    private let codexMigration: () -> GuestCodexMigration.Request?
    private let homebrewJob: Bool
    private let onlineJob: Bool
    private let codexArchiveJob: Bool
    private var requestsDetails: Bool
    private var prefersSetupPlan = true
    var developerToolsID: UUID?
    private var activeConnection: VZVirtioSocketConnection?

    init(
        device: VZVirtioSocketDevice, requestsDetails: Bool, developerToolsID: UUID? = nil,
        setupPlan: @escaping () -> GuestSetupPlan? = { nil }, homebrewJob: Bool = false, onlineJob: Bool = false,
        codexArchiveJob: Bool = false,
        codexMigration: @escaping () -> GuestCodexMigration.Request? = { nil },
        onContact: @escaping (GuestStatusWire.Contact) -> Void
    ) {
        self.onContact = onContact
        self.requestsDetails = requestsDetails
        self.developerToolsID = developerToolsID
        self.setupPlan = setupPlan
        self.codexMigration = codexMigration
        self.homebrewJob = homebrewJob
        self.onlineJob = onlineJob
        self.codexArchiveJob = codexArchiveJob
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
        let homebrewJob = self.homebrewJob
        let onlineJob = self.onlineJob
        let codexArchiveJob = self.codexArchiveJob
        let migration = codexMigration()
        let plan = jobID == nil || prefersSetupPlan ? setupPlan() : nil
        if jobID != nil, !request { prefersSetupPlan.toggle() }
        Task {
            defer {
                activeConnection?.close()
                activeConnection = nil
            }
            let verified = await GuestSocketIO.perform {
                defer { close(descriptor) }
                return GuestStatusWire.checkGuest(
                    on: descriptor, requestDetails: request, developerToolsID: jobID, setupPlan: plan,
                    homebrewJob: homebrewJob, onlineJob: onlineJob, codexArchiveJob: codexArchiveJob,
                    codexMigration: migration)
            }
            if let verified {
                requestsDetails = false
                onContact(verified)
            }
        }
        return true
    }
}
