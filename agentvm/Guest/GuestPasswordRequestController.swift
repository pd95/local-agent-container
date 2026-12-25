import AppKit
import Darwin
import Observation

@MainActor
@Observable
final class GuestPasswordRequestController {
    enum Phase: Equatable {
        case idle, waiting, approved, copying, complete, denied, expired, unavailable, clipboardChanged
    }

    private(set) var phase = Phase.idle
    @ObservationIgnored private var identity: GuestPasswordRequestWire.Identity?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var approvalExpiry: Task<Void, Never>?
    @ObservationIgnored private var clipboardExpiry: Task<Void, Never>?
    @ObservationIgnored private var clipboardOwnership: GuestPasswordClipboard.Ownership?

    var requestID: UUID? { identity?.id }

    func begin() {
        guard work == nil, phase != .approved else { return }
        guard GuestInstall.isInstalled, let identity = Self.consoleIdentity(UUID()) else {
            phase = .unavailable
            return
        }
        approvalExpiry?.cancel()
        approvalExpiry = nil
        self.identity = identity
        phase = .waiting
        work = Task { [weak self] in
            let deadline = ContinuousClock.now + .seconds(60)
            var action = GuestPasswordRequestWire.Action.request
            while !Task.isCancelled, .now < deadline {
                let reply = await Self.exchange(action, for: identity)
                guard let self, self.identity == identity else { return }
                guard reply?.status == .waiting else {
                    if let status = reply?.status { receive(status) } else { phase = .unavailable }
                    work = nil
                    return
                }
                action = .check
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
            guard let self, self.identity == identity else { return }
            phase = .expired
            work = nil
        }
    }

    func copy() {
        copy(requestID: requestID)
    }

    func copy(requestID: UUID?) {
        guard work == nil, phase == .approved, let identity, identity.id == requestID,
            Self.consoleIdentity(identity.id) == identity
        else {
            return
        }
        phase = .copying
        approvalExpiry?.cancel()
        let previous = NSPasteboard.general.changeCount
        work = Task { [weak self] in
            let reply = await Self.exchange(.copy, for: identity)
            guard let self, self.identity == identity, !Task.isCancelled else { return }
            defer { work = nil }
            guard Self.consoleIdentity(identity.id) == identity, let reply else {
                phase = .unavailable
                return
            }
            guard reply.status == .copied, let password = reply.password else {
                receive(reply.status)
                return
            }
            guard let ownership = GuestPasswordClipboard.copy(password, to: .general, replacing: previous) else {
                phase = .clipboardChanged
                return
            }
            clipboardOwnership = ownership
            clipboardExpiry?.cancel()
            clipboardExpiry = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                self?.clearClipboard()
            }
            phase = .complete
        }
    }

    func cancel(requestID: UUID) {
        guard identity?.id == requestID, phase == .waiting || phase == .approved else { return }
        cancel()
    }

    func cancel() {
        if let identity {
            Task { _ = await Self.exchange(.cancel, for: identity) }
        }
        identity = nil
        work?.cancel()
        work = nil
        approvalExpiry?.cancel()
        approvalExpiry = nil
        phase = .idle
    }

    func clearClipboard() {
        guard let clipboardOwnership else { return }
        GuestPasswordClipboard.clear(.general, matching: clipboardOwnership)
        self.clipboardOwnership = nil
        if phase == .complete { phase = .idle }
    }

    private func receive(_ status: GuestPasswordRequestWire.Status) {
        switch status {
        case .approved:
            phase = .approved
            approvalExpiry = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                if let self, phase == .approved { phase = .expired }
            }
        case .waiting: phase = .waiting
        case .unavailable: phase = .unavailable
        case .denied: phase = .denied
        case .expired: phase = .expired
        case .copied: phase = .unavailable
        }
    }

    private static func consoleIdentity(_ id: UUID) -> GuestPasswordRequestWire.Identity? {
        guard let evidence = GuestBoot.restartEvidence(), let user = getpwuid(evidence.consoleUser),
            let username = String(validatingCString: user.pointee.pw_name)
        else { return nil }
        return .init(
            id: id, boot: evidence.guestBoot, userID: evidence.consoleUser, username: username,
            accountID: GuestLocalAdministrator.accountID(username: username, uid: evidence.consoleUser))
    }

    private static func exchange(
        _ action: GuestPasswordRequestWire.Action, for identity: GuestPasswordRequestWire.Identity
    ) async -> GuestPasswordRequestWire.Reply? {
        await GuestSocketIO.perform { GuestPasswordRequestWire.exchange(.init(identity: identity, action: action)) }
    }
}
