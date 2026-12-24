import Foundation
import Testing

@testable import AgentVM

@MainActor
struct VMSavedRelayTests {
    enum StartupRevocation: CaseIterable { case authorizationRemoved, guestReplaced, runnerFinished }

    @Test(.timeLimit(.minutes(1)), arguments: StartupRevocation.allCases)
    func revocationSuppressesLateReadinessAndDoesNotRestart(_ revocation: StartupRevocation) async throws {
        let fixture = Fixture(readyAfterRelease: true)
        defer { fixture.release() }
        fixture.relay.advance()
        let startup = try #require(fixture.relay.task)
        await fixture.waitForStart()
        #expect(fixture.latest?.phase == .starting)
        switch revocation {
        case .authorizationRemoved:
            // Simulate a CLI revocation before the runner's next status poll.
            fixture.permission = nil
        case .guestReplaced:
            fixture.guest = Fixture.session()
            fixture.relay.advance()
        case .runnerFinished:
            _ = fixture.relay.finish()
        }
        fixture.release()
        await startup.value
        fixture.relay.advance()
        #expect(fixture.tasksCancelled == 1)
        #expect(fixture.starts == 1)
        #expect(fixture.relay.task == nil)
        #expect(!fixture.statuses.contains { $0?.phase == .ready })
    }

    @Test(.timeLimit(.minutes(1)))
    func stoppingInTheGuestStaysEndedUntilRetryOrNewBoot() async throws {
        let fixture = Fixture()
        defer { fixture.release() }
        fixture.relay.advance()
        let active = try #require(fixture.relay.task)
        await fixture.waitForStart()
        #expect(fixture.latest?.phase == .ready)
        fixture.release()
        await active.value
        fixture.relay.advance()
        fixture.relay.advance()
        #expect(fixture.starts == 1)
        #expect(fixture.latest?.phase == .ended)
        #expect(fixture.relay.task == nil)

        fixture.relay.retry()
        let retried = try #require(fixture.relay.task)
        await fixture.waitForStart()
        #expect(fixture.starts == 2)
        #expect(fixture.latest?.phase == .ready)
        fixture.release()
        await retried.value

        let reboot = Fixture()
        defer { reboot.release() }
        reboot.permission = fixture.permission
        reboot.relay.advance()
        let afterBoot = try #require(reboot.relay.task)
        await reboot.waitForStart()
        #expect(reboot.starts == 1)
        #expect(reboot.latest?.phase == .ready)
        reboot.release()
        await afterBoot.value
    }

    @MainActor
    private final class Fixture {
        var permission: VMRelayAuthorization? = .init(id: UUID(), vm: UUID(), registration: UUID(), guestUser: 501)
        var guest = Fixture.session()
        private(set) var statuses: [VMRelayStatus?] = []
        var latest: VMRelayStatus? { statuses.last ?? nil }
        private(set) var starts = 0
        private(set) var tasksCancelled = 0
        private let readyAfterRelease: Bool
        private var waiting: CheckedContinuation<Void, Never>?
        private let arrivals = AsyncStream<Void>.makeStream()

        init(readyAfterRelease: Bool = false) { self.readyAfterRelease = readyAfterRelease }

        lazy var relay = VMSavedRelay(
            authorization: { [weak self] in self?.permission }, guest: { [weak self] in self?.guest },
            commandRouteActive: { false }, guestHint: { "Waiting for Guest" },
            start: { [weak self] _, _, ready in
                guard let self else { throw CancellationError() }
                starts += 1
                if !readyAfterRelease { ready() }
                await withCheckedContinuation {
                    waiting = $0
                    arrivals.continuation.yield(())
                }
                if readyAfterRelease { ready() }
                if Task.isCancelled { tasksCancelled += 1 }
                try Task.checkCancellation()
            }, publish: { [weak self] status in self?.statuses.append(status) })

        func waitForStart() async {
            var iterator = arrivals.stream.makeAsyncIterator()
            _ = await iterator.next()
        }

        func release() {
            let completion = waiting
            waiting = nil
            completion?.resume()
        }

        static func session() -> GuestExecWire.Session {
            .init(version: GuestExecWire.version, guestBoot: UUID(), effectiveUser: 501, appSession: UUID())
        }
    }
}
