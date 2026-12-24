import Foundation

@MainActor
final class VMSavedRelay {
    typealias Start =
        @MainActor (VMRelayAuthorization, @MainActor () -> Bool, @MainActor () -> Void) async throws -> Void

    private let authorization: () throws -> VMRelayAuthorization?
    private let guest: () -> GuestExecWire.Session?
    private let commandRouteActive: () -> Bool
    private let guestHint: () -> String
    private let start: Start
    private let publish: (VMRelayStatus?) -> Void
    private(set) var task: Task<Void, Never>?
    private var activeGuest: GuestExecWire.Session?
    private var attempt: VMRelayAuthorization?
    private var outcome: VMRelayStatus?
    private var finished = false

    init(
        authorization: @escaping () throws -> VMRelayAuthorization?, guest: @escaping () -> GuestExecWire.Session?,
        commandRouteActive: @escaping () -> Bool, guestHint: @escaping () -> String,
        start: @escaping Start, publish: @escaping (VMRelayStatus?) -> Void
    ) {
        self.authorization = authorization
        self.guest = guest
        self.commandRouteActive = commandRouteActive
        self.guestHint = guestHint
        self.start = start
        self.publish = publish
    }

    func advance() {
        guard !finished else { return }
        let permission: VMRelayAuthorization?
        do { permission = try authorization() } catch {
            task?.cancel()
            let phase: VMRelayStatus.Phase = task == nil ? .unavailable : .stopping
            publish(.init(phase: phase, saved: true, detail: error.localizedDescription))
            return
        }
        if let task {
            if permission != attempt || guest() != activeGuest {
                task.cancel()
                publish(.init(phase: .stopping, saved: permission != nil, detail: "Stopping the relay."))
            }
            return
        }
        if commandRouteActive() {
            let detail = "Running from a Mac command. Stop it from that command or AgentVM-Guest."
            publish(.init(phase: .command, saved: permission != nil, detail: detail))
            if let permission, attempt != permission {
                attempt = permission
                outcome = ended("The Mac command ended. Choose Retry Relay to start again.")
            }
            return
        }
        guard let permission else {
            publish(nil)
            return
        }
        if attempt == permission, let outcome {
            publish(outcome)
            return
        }
        guard let guest = guest() else {
            publish(.init(phase: .waiting, saved: true, detail: guestHint()))
            return
        }
        guard guest.effectiveUser == permission.guestUser else {
            let detail = "The saved relay belongs to a different guest user."
            publish(.init(phase: .unavailable, saved: true, detail: detail))
            return
        }
        launch(permission, for: guest)
    }

    func retry() {
        guard !finished, task == nil, !commandRouteActive() else { return }
        attempt = nil
        outcome = nil
        advance()
    }

    func finish() -> Task<Void, Never>? {
        finished = true
        task?.cancel()
        return task
    }

    private func launch(_ permission: VMRelayAuthorization, for guest: GuestExecWire.Session) {
        attempt = permission
        activeGuest = guest
        outcome = nil
        publish(.init(phase: .starting, saved: true, detail: "Starting ChatGPT on the Mac."))
        task = Task {
            defer {
                task = nil
                activeGuest = nil
                advance()
            }
            @MainActor func canStart() -> Bool {
                !finished && !Task.isCancelled && self.guest() == guest && (try? authorization()) == permission
            }
            do {
                guard canStart() else { throw CancellationError() }
                try await start(permission, canStart) {
                    guard canStart() else {
                        self.task?.cancel()
                        return
                    }
                    self.publish(.init(phase: .ready, saved: true, detail: "ChatGPT on the Mac is ready."))
                }
                outcome = ended("Relay ended. Choose Retry Relay to start again.")
            } catch is CancellationError {
                outcome = ended("Relay stopped for this boot.")
            } catch {
                outcome = .init(phase: .unavailable, saved: true, detail: error.localizedDescription)
            }
        }
    }

    private func ended(_ detail: String) -> VMRelayStatus {
        .init(phase: .ended, saved: true, detail: detail)
    }
}
