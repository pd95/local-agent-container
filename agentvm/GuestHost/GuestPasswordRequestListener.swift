import Darwin
import Foundation
import LocalAuthentication
import Virtualization

@MainActor
final class GuestPasswordRequestListener: NSObject, @preconcurrency VZVirtioSocketListenerDelegate {
    struct Pending {
        let identity: GuestPasswordRequestWire.Identity
        let deadline: ContinuousClock.Instant
        let status: GuestPasswordRequestWire.Status
        var authenticating = false

        func matches(_ request: GuestPasswordRequestWire.Identity, status: GuestPasswordRequestWire.Status) -> Bool {
            identity == request && self.status == status && .now < deadline
        }

        func permitsCopy(for request: GuestPasswordRequestWire.Identity, consoleVisible: Bool) -> Bool {
            consoleVisible && matches(request, status: .approved)
        }
    }

    private let device: VZVirtioSocketDevice
    private let listener = VZVirtioSocketListener()
    private let subject: VMAdministratorKeychain.Subject
    private let target: VMAdministratorKeychain.Target
    private let library: VMLibrary
    private let bootIsCurrent: () -> Bool
    private let consoleIsVisible: () -> Bool
    private let onUpdate: (GuestPasswordRequestWire.Identity?, Bool) -> Void
    private var pending: Pending?
    private var requestedEntry: VMAdministratorKeychain.Summary?
    private var approvedEntry: VMAdministratorKeychain.Entry?
    private var lastFinishedRequest: UUID?
    private var expires: Task<Void, Never>?
    private var authentication: LAContext?
    private var connection: VZVirtioSocketConnection?
    private var descriptor: Int32?
    private var stopped = false

    init(
        device: VZVirtioSocketDevice, subject: VMAdministratorKeychain.Subject, target: VMAdministratorKeychain.Target,
        library: VMLibrary, bootIsCurrent: @escaping () -> Bool, consoleIsVisible: @escaping () -> Bool,
        onUpdate: @escaping (GuestPasswordRequestWire.Identity?, Bool) -> Void
    ) {
        self.device = device
        self.subject = subject
        self.target = target
        self.library = library
        self.bootIsCurrent = bootIsCurrent
        self.consoleIsVisible = consoleIsVisible
        self.onUpdate = onUpdate
        super.init()
        listener.delegate = self
        device.setSocketListener(listener, forPort: GuestPasswordRequestWire.port)
    }

    func stop() {
        stopped = true
        consoleClosed()
        device.removeSocketListener(forPort: GuestPasswordRequestWire.port)
    }

    func consoleClosed() {
        cancel()
        if let descriptor { _ = shutdown(descriptor, SHUT_RDWR) }
        connection?.close()
    }

    func cancel() {
        authentication?.invalidate()
        authentication = nil
        if let pending { lastFinishedRequest = pending.identity.id }
        pending = nil
        requestedEntry = nil
        approvedEntry = nil
        expires?.cancel()
        expires = nil
        onUpdate(nil, false)
    }

    func deny(_ request: GuestPasswordRequestWire.Identity) {
        guard let pending, pending.matches(request, status: .waiting) else { return }
        authentication?.invalidate()
        authentication = nil
        setStatus(.denied, for: pending.identity, duration: .seconds(5))
    }

    func approve(_ request: GuestPasswordRequestWire.Identity) async {
        guard var pending, pending.matches(request, status: .waiting), !pending.authenticating,
            consoleIsVisible(), checkedStore() != nil
        else { return }
        pending.authenticating = true
        self.pending = pending
        onUpdate(pending.identity, true)
        let context = LAContext()
        context.localizedCancelTitle = String(localized: "Don’t Allow")
        authentication = context
        defer { if authentication === context { authentication = nil } }
        let reason = String(
            localized: "Allow “\(subject.name)” to copy the saved password for “\(request.username)” once.")
        let authenticated =
            (try? await VMAdministratorKeychain.approveDisclosure(for: subject.name, reason: reason, context: context))
            == true
        guard let current = self.pending, current.matches(request, status: .waiting), current.authenticating,
            authentication === context
        else { return }
        guard authenticated, consoleIsVisible(), let store = checkedStore(), let entry = try? store.entry(),
            entry.summary.matches(username: request.username, accountID: request.accountID),
            requestedEntry == entry.summary
        else {
            deny(request)
            return
        }
        approvedEntry = entry
        setStatus(.approved, for: current.identity, duration: .seconds(30))
    }

    func listener(
        _ listener: VZVirtioSocketListener, shouldAcceptNewConnection incoming: VZVirtioSocketConnection,
        from socketDevice: VZVirtioSocketDevice
    ) -> Bool {
        guard !stopped, socketDevice === device, connection == nil, bootIsCurrent() else { return false }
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
            let deadline = ContinuousClock.now + .seconds(2)
            let request = await GuestSocketIO.perform {
                guard GuestSocketIO.prepare(descriptor) else { return nil as GuestPasswordRequestWire.Request? }
                return GuestSocketIO.readMessage(
                    GuestPasswordRequestWire.Request.self, on: descriptor, deadline: deadline)
            }
            guard let request, request.identity.isValid, !stopped, bootIsCurrent(), .now < deadline else { return }
            let copyDeadline = min(pending?.deadline ?? deadline, deadline)
            let reply = response(to: request)
            let writeDeadline = reply.status == .copied ? copyDeadline : deadline
            if reply.status == .copied {
                guard .now < writeDeadline, bootIsCurrent(), consoleIsVisible() else { return }
            }
            _ = await GuestSocketIO.perform {
                GuestSocketIO.writeMessage(reply, on: descriptor, deadline: writeDeadline)
            }
        }
        return true
    }

    private func response(to request: GuestPasswordRequestWire.Request) -> GuestPasswordRequestWire.Reply {
        let identity = request.identity
        if let pending, .now >= pending.deadline { cancel() }
        if request.action == .request, pending == nil {
            guard identity.id != lastFinishedRequest else { return .init(status: .expired) }
            guard let store = checkedStore(), let summary = try? store.summary(),
                summary.matches(username: identity.username, accountID: identity.accountID)
            else {
                return .init(status: .unavailable)
            }
            requestedEntry = summary
            setStatus(.waiting, for: identity, duration: .seconds(60))
        }
        guard let pending, pending.identity == identity else { return .init(status: .expired) }
        switch request.action {
        case .request, .check:
            return .init(status: pending.status)
        case .cancel:
            cancel()
            return .init(status: .denied)
        case .copy:
            guard pending.permitsCopy(for: identity, consoleVisible: consoleIsVisible()) else {
                return .init(status: .denied)
            }
            let entry = approvedEntry
            cancel()
            guard let store = checkedStore(), let entry,
                entry.summary.matches(username: identity.username, accountID: identity.accountID),
                (try? store.isCurrent(entry)) == true
            else {
                return .init(status: .unavailable)
            }
            return .init(status: .copied, password: entry.credential.password)
        }
    }

    private func checkedStore() -> VMAdministratorKeychain? {
        guard !stopped, bootIsCurrent(), (try? subject.target(in: library)) == target else { return nil }
        return VMAdministratorKeychain(target: target)
    }

    private func setStatus(
        _ status: GuestPasswordRequestWire.Status, for identity: GuestPasswordRequestWire.Identity, duration: Duration
    ) {
        let deadline = ContinuousClock.now + duration
        pending = Pending(identity: identity, deadline: deadline, status: status)
        onUpdate(status == .waiting ? identity : nil, false)
        expires?.cancel()
        expires = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            self?.cancel()
        }
    }
}
