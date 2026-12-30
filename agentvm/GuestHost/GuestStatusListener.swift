import Darwin
import Foundation
import Virtualization

struct GuestSystemPolling {
    private var next: ContinuousClock.Instant?

    mutating func requestsSample(at now: ContinuousClock.Instant, available: Bool, hasFeatureFrame: Bool) -> Bool {
        guard available else { return false }
        if let next {
            guard now >= next else { return false }
        } else if hasFeatureFrame {
            next = now + .seconds(1)
            return false
        }
        next = now + .seconds(15)
        return true
    }
}

// Virtualization dispatches the delegate on the VM's main queue.
@MainActor
final class GuestStatusListener: NSObject, @preconcurrency VZVirtioSocketListenerDelegate {
    private let listener = VZVirtioSocketListener()
    private let onContact: (GuestStatusWire.Contact) -> Void
    private let setupPlan: () -> GuestSetupPlan?
    private let codexMigration: () -> GuestCodexMigration.Request?
    private let observesSystem: () -> Bool
    private let requestsExec: () -> Bool
    private let computerName: GuestComputerName?
    private var requestsDetails: Bool
    private var prefersExec = true
    private var systemPolling = GuestSystemPolling()
    private var nextWorkspace = ContinuousClock.now
    var workspace: GuestWorkspace.Request? {
        didSet { if workspace != oldValue { nextWorkspace = .now } }
    }
    var shutdown: GuestShutdown.Request?
    var checkingShutdown = false
    var update: GuestUpdate.Request?
    var checkingUpdate = false
    var administrator: GuestAdministratorVerification.Status? {
        didSet { if administrator != oldValue { refreshAdministrator = true } }
    }
    private var refreshAdministrator = false
    private var activeConnection: VZVirtioSocketConnection?

    init(
        device: VZVirtioSocketDevice, requestsDetails: Bool,
        setupPlan: @escaping () -> GuestSetupPlan? = { nil },
        codexMigration: @escaping () -> GuestCodexMigration.Request? = { nil },
        observesSystem: @escaping () -> Bool = { false },
        requestsExec: @escaping () -> Bool = { false },
        computerName: GuestComputerName? = nil,
        onContact: @escaping (GuestStatusWire.Contact) -> Void
    ) {
        self.onContact = onContact
        self.requestsDetails = requestsDetails
        self.setupPlan = setupPlan
        self.codexMigration = codexMigration
        self.observesSystem = observesSystem
        self.requestsExec = requestsExec
        self.computerName = computerName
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
        let migration = codexMigration()
        let plan = setupPlan()
        let pending = shutdown
        let administrator = self.administrator
        let computerName = self.computerName
        let update = self.update
        self.update = nil
        shutdown = nil
        let sample =
            checkingShutdown || checkingUpdate || update != nil || refreshAdministrator
            || systemPolling.requestsSample(
                at: .now, available: !request && migration == nil && observesSystem(),
                hasFeatureFrame: plan != nil)
        refreshAdministrator = false
        let projects =
            !request && !sample && migration == nil && pending == nil && .now >= nextWorkspace
            ? workspace : nil
        if projects != nil { nextWorkspace = .now + .seconds(4) }
        let canRequestExec = !request && !sample && migration == nil && projects == nil && requestsExec()
        let exec = canRequestExec && (plan == nil || prefersExec)
        if canRequestExec, plan != nil { prefersExec.toggle() }
        Task {
            defer {
                activeConnection?.close()
                activeConnection = nil
            }
            let verified = await GuestSocketIO.perform {
                defer { close(descriptor) }
                return GuestStatusWire.checkGuest(
                    on: descriptor, requestDetails: request, setupPlan: plan,
                    codexMigration: migration, requestSystem: sample, requestExec: exec, shutdown: pending,
                    administrator: administrator, update: update, computerName: computerName, workspace: projects)
            }
            if let verified {
                requestsDetails = false
                onContact(verified)
            }
        }
        return true
    }
}
