import Darwin
import Foundation
import LocalAuthentication
import Virtualization

@MainActor
final class GuestAdministratorEnrollmentListener: NSObject, @preconcurrency VZVirtioSocketListenerDelegate {
    typealias Wire = GuestAdministratorEnrollmentWire

    private let device: VZVirtioSocketDevice
    private let listener = VZVirtioSocketListener()
    private let name: String
    private let keychain: (Wire.Offer) -> VMAdministratorKeychain?
    private let consoleIsVisible: () -> Bool
    private let update: (Wire.Offer?, Bool) -> Void
    private let verify: (Wire.Offer, String?, Int32) async throws -> GuestAdministratorVerification.Result
    private var connection: VZVirtioSocketConnection?
    private var socket: Int32?
    private var offer: Wire.Offer?
    private var decision: Wire.Reply?
    private var authentication: LAContext?
    private var expires = ContinuousClock.now
    private var revoked = false
    private(set) var acceptsEnrollment = true

    init(
        device: VZVirtioSocketDevice, name: String,
        keychain: @escaping (Wire.Offer) -> VMAdministratorKeychain?, consoleIsVisible: @escaping () -> Bool,
        verify: @escaping (Wire.Offer, String?, Int32) async throws -> GuestAdministratorVerification.Result,
        update: @escaping (Wire.Offer?, Bool) -> Void
    ) {
        self.device = device
        self.name = name
        self.keychain = keychain
        self.consoleIsVisible = consoleIsVisible
        self.verify = verify
        self.update = update
        super.init()
        listener.delegate = self
        device.setSocketListener(listener, forPort: Wire.port)
    }

    func stop() {
        revoke()
        device.removeSocketListener(forPort: Wire.port)
    }

    func disableEnrollment() { acceptsEnrollment = false }

    func revoke() {
        revoked = true
        clear()
        if let socket { _ = shutdown(socket, SHUT_RDWR) }
    }

    func deny(_ request: Wire.Offer) {
        guard offer == request, decision == nil else { return }
        authentication?.invalidate()
        authentication = nil
        decision = .init(status: .denied)
        update(nil, false)
    }

    func approve(_ request: Wire.Offer) async {
        guard offer == request, decision == nil, authentication == nil, .now < expires,
            consoleIsVisible(), keychain(request) != nil
        else { return }
        let context = LAContext()
        authentication = context
        update(request, true)
        let reason =
            switch request.operation {
            case .recheck: "Verify the saved administrator password for \(name) in the guest."
            case .update: "Verify and replace the saved administrator password for \(name) in the Mac Keychain."
            case nil: "Save the administrator password for \(name) in the Mac Keychain."
            }
        let allowed = (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) == true
        guard authentication === context, offer == request, decision == nil, .now < expires else { return }
        authentication = nil
        guard allowed, consoleIsVisible(), keychain(request) != nil else {
            deny(request)
            return
        }
        decision = .init(status: .approved, challenge: UUID())
        update(nil, false)
    }

    func listener(
        _ listener: VZVirtioSocketListener, shouldAcceptNewConnection incoming: VZVirtioSocketConnection,
        from socketDevice: VZVirtioSocketDevice
    ) -> Bool {
        guard socketDevice === device, connection == nil, consoleIsVisible() else { return false }
        let descriptor = fcntl(incoming.fileDescriptor, F_DUPFD_CLOEXEC, 3)
        guard descriptor >= 0 else { return false }
        socket = descriptor
        connection = incoming
        revoked = false
        Task {
            defer {
                clear()
                close(descriptor)
                socket = nil
                connection?.close()
                connection = nil
            }
            let request = await GuestSocketIO.perform {
                guard GuestSocketIO.prepare(descriptor) else { return nil as Wire.Offer? }
                return GuestSocketIO.readMessage(Wire.Offer.self, on: descriptor, deadline: .now + .seconds(2))
            }
            guard !revoked, consoleIsVisible(), let request, request.guest.isValid,
                request.isLive || (request.operation == nil && request.status == nil && acceptsEnrollment),
                let store = keychain(request)
            else { return }
            await receive(request, store: store, on: descriptor)
        }
        return true
    }

    private func receive(_ request: Wire.Offer, store: VMAdministratorKeychain, on descriptor: Int32) async {
        if request.operation == nil, let status = existingEntryStatus(in: store) {
            await send(.init(status: status), on: descriptor)
            return
        }
        expires = .now + .seconds(60)
        offer = request
        update(request, false)
        while offer == request, decision == nil, .now < expires {
            var input = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            // The Guest has nothing to send until it receives an approval challenge.
            if poll(&input, 1, 0) != 0 { return }
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
        }
        guard offer == request else { return }
        guard .now < expires, let decision else {
            await send(.init(status: .expired), on: descriptor)
            return
        }
        let deadline = min(expires, .now + .seconds(4))
        guard let challenge = decision.challenge else {
            await send(decision, on: descriptor)
            return
        }
        guard consoleIsVisible(), let store = keychain(request) else { return }
        if request.operation == .recheck {
            await verifyLive(request, password: nil, on: descriptor)
            return
        }
        if request.operation == nil, let status = existingEntryStatus(in: store) {
            await send(.init(status: status), on: descriptor)
            return
        }
        let submission: Wire.Submission? = await GuestSocketIO.perform {
            guard GuestSocketIO.writeMessage(decision, on: descriptor, deadline: deadline) else { return nil }
            return GuestSocketIO.readMessage(Wire.Submission.self, on: descriptor, deadline: deadline)
        }
        guard offer == request, .now < deadline, consoleIsVisible(), let store = keychain(request),
            let submission, submission.matches(challenge)
        else { return }
        if request.operation == .update {
            await verifyLive(request, password: submission.password, on: descriptor)
            return
        }
        clear()
        let status: Wire.Status
        do {
            let credential = try VMAdministratorKeychain.Credential(
                username: request.guest.username, password: submission.password)
            status = try store.addIfAbsent(credential) ? .saved : .alreadySaved
            acceptsEnrollment = false
        } catch {
            status = .unavailable
        }
        await send(.init(status: status), on: descriptor)
    }

    private func verifyLive(_ request: Wire.Offer, password: String?, on descriptor: Int32) async {
        let result = try? await verify(request, password, descriptor)
        guard offer == request, !revoked else { return }
        let status: Wire.Status =
            switch result {
            case .verified: request.operation == .update ? .saved : .verified
            case .rejected: .rejected
            case .unavailable, nil: .unavailable
            }
        await send(.init(status: status), on: descriptor)
    }

    private func existingEntryStatus(in store: VMAdministratorKeychain) -> Wire.Status? {
        do {
            guard try store.savedUsername() != nil else { return nil }
            acceptsEnrollment = false
            return .alreadySaved
        } catch {
            return .unavailable
        }
    }

    private func send(_ reply: Wire.Reply, on descriptor: Int32) async {
        _ = await GuestSocketIO.perform {
            GuestSocketIO.writeMessage(reply, on: descriptor, deadline: .now + .seconds(2))
        }
    }

    private func clear() {
        authentication?.invalidate()
        authentication = nil
        offer = nil
        decision = nil
        update(nil, false)
    }
}
