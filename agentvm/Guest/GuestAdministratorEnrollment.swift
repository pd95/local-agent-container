import Darwin
import Foundation
import Observation

@MainActor
@Observable
final class GuestAdministratorEnrollment {
    enum Phase: Equatable {
        case idle, validating, waiting, saving, saved, denied, expired, alreadySaved, incorrect, notAdministrator
        case unavailable, verified
    }

    private(set) var phase = Phase.idle
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var socket: Int32?

    var busy: Bool { phase == .validating || phase == .waiting || phase == .saving }
    private(set) var checking: GuestAdministratorVerification.Status?

    var checkMessage: String? {
        switch phase {
        case .waiting: "Approve the request in the VM console on your Mac."
        case .denied: "The Mac declined the request."
        case .expired: "Mac approval expired. Choose Recheck to try again."
        case .unavailable: "Unable to check. Open the VM console on your Mac and try again."
        default: nil
        }
    }

    func receivedStatus(_ status: GuestAdministratorVerification.Status?) {
        guard let checking, !busy else { return }
        if status != checking { cancel() }
    }

    var username: String? { Self.consoleIdentity(UUID())?.username }

    func requestCheck(_ status: GuestAdministratorVerification.Status, password: String? = nil) {
        guard work == nil else { return }
        checking = password == nil ? status : nil
        guard GuestInstall.isInstalled, let guest = Self.consoleIdentity(UUID()) else {
            phase = .unavailable
            return
        }
        let offer = GuestAdministratorEnrollmentWire.Offer(
            guest: guest, plan: UUID(), hostBoot: status.boot, operation: password == nil ? .recheck : .update,
            status: status)
        guard offer.isLive else {
            phase = .unavailable
            return
        }
        work = Task {
            defer { work = nil }
            await submit(password, offer: offer)
        }
    }

    func begin(password: String, plan: GuestSetupPlan) {
        guard work == nil, GuestInstall.isInstalled, plan.offersAdministratorEnrollment == true,
            let boot = plan.bootID, let guest = Self.consoleIdentity(UUID())
        else { return }
        checking = nil
        phase = .validating
        let offer = GuestAdministratorEnrollmentWire.Offer(guest: guest, plan: plan.id, hostBoot: boot)
        work = Task {
            defer { work = nil }
            let verification = await GuestSocketIO.perform {
                GuestLocalAdministrator.verify(username: guest.username, uid: guest.userID, password: password)
            }
            guard !Task.isCancelled else { return }
            switch verification {
            case .incorrect: phase = .incorrect
            case .notAdministrator: phase = .notAdministrator
            case .unavailable: phase = .unavailable
            case .accepted: await submit(password, offer: offer)
            }
        }
    }

    func cancel() {
        work?.cancel()
        if let socket { _ = shutdown(socket, SHUT_RDWR) }
        phase = .idle
        checking = nil
    }

    private func submit(_ password: String?, offer: GuestAdministratorEnrollmentWire.Offer) async {
        guard Self.consoleIdentity(offer.guest.id) == offer.guest else {
            phase = .unavailable
            return
        }
        let descriptor = Darwin.socket(AF_VSOCK, SOCK_STREAM, 0)
        guard descriptor >= 0 else {
            phase = .unavailable
            return
        }
        socket = descriptor
        defer {
            close(descriptor)
            socket = nil
        }
        phase = .waiting
        let decision = await GuestSocketIO.perform {
            let deadline = ContinuousClock.now + .seconds(2)
            guard GuestSocketIO.prepare(descriptor),
                GuestSocketIO.connectToHost(
                    descriptor, port: GuestAdministratorEnrollmentWire.port, deadline: deadline),
                GuestSocketIO.writeMessage(offer, on: descriptor, deadline: deadline)
            else { return nil as GuestAdministratorEnrollmentWire.Reply? }
            return GuestSocketIO.readMessage(
                GuestAdministratorEnrollmentWire.Reply.self, on: descriptor,
                deadline: .now + .seconds(offer.operation == .recheck ? 85 : 65))
        }
        guard !Task.isCancelled else { return }
        if offer.operation == .recheck, let decision, decision.isSubmissionResult {
            receive(decision.status)
            return
        }
        guard let decision, decision.isApprovalDecision else {
            phase = .unavailable
            return
        }
        guard decision.status == .approved, let challenge = decision.challenge else {
            receive(decision.status)
            return
        }
        guard let password, Self.consoleIdentity(offer.guest.id) == offer.guest else {
            phase = .unavailable
            return
        }
        phase = .saving
        let result: GuestAdministratorEnrollmentWire.Reply? = await GuestSocketIO.perform {
            let deadline = ContinuousClock.now + .seconds(4)
            let submission = GuestAdministratorEnrollmentWire.Submission(challenge: challenge, password: password)
            guard GuestSocketIO.writeMessage(submission, on: descriptor, deadline: deadline) else { return nil }
            return GuestSocketIO.readMessage(
                GuestAdministratorEnrollmentWire.Reply.self, on: descriptor,
                deadline: offer.operation == .update ? .now + .seconds(25) : deadline)
        }
        guard !Task.isCancelled else { return }
        guard let result, result.isSubmissionResult else {
            phase = .unavailable
            return
        }
        receive(result.status)
    }

    private func receive(_ status: GuestAdministratorEnrollmentWire.Status) {
        switch status {
        case .saved: phase = .saved
        case .verified: phase = .verified
        case .rejected: phase = .incorrect
        case .denied: phase = .denied
        case .expired: phase = .expired
        case .alreadySaved: phase = .alreadySaved
        case .unavailable, .approved: phase = .unavailable
        }
    }

    private static func consoleIdentity(_ id: UUID) -> GuestPasswordRequestWire.Identity? {
        guard let evidence = GuestBoot.restartEvidence(), let user = getpwuid(evidence.consoleUser),
            let name = String(validatingCString: user.pointee.pw_name)
        else { return nil }
        return .init(id: id, boot: evidence.guestBoot, userID: evidence.consoleUser, username: name)
    }
}
