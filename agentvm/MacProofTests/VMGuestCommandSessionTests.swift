import Darwin
import Foundation
import Testing

@testable import AgentVM

struct VMGuestCommandSessionTests {
    @Test func toleratesMissedPollsAndExpiresAfterAwakeGracePeriod() {
        let now = SuspendingClock.now
        let session = identity()
        var access = VMGuestCommandSession()
        access.observe(contact(session), at: now)
        access.observe(.init(details: nil, checkedExec: true), at: now.advanced(by: .seconds(9)))
        access.observe(.init(details: nil), at: now.advanced(by: .seconds(13)))
        access.expire(at: now.advanced(by: .seconds(19)))
        #expect(access.readiness == .ready)

        let resumed = now.advanced(by: .seconds(20))
        access.observe(contact(session), at: resumed)
        access.expire(at: resumed.advanced(by: .seconds(23)))
        #expect(access.readiness == .ready)
        access.expire(at: resumed.advanced(by: .seconds(24)))
        access.observe(contact(session), at: resumed.advanced(by: .seconds(25)))
        #expect(access.readiness == .revoked)
    }

    @Test(arguments: [false, true])
    func immediatelyRevokesOnConfirmedLossOrChange(changed: Bool) {
        let now = SuspendingClock.now
        let session = identity()
        var access = VMGuestCommandSession()
        access.observe(contact(session), at: now)
        access.observe(contact(changed ? identity() : nil), at: now.advanced(by: .seconds(1)))
        access.observe(contact(session), at: now.advanced(by: .seconds(2)))
        #expect(access.readiness == .revoked)
        #expect(access.pinned == session)
    }

    private func identity() -> GuestExecWire.Session {
        .init(version: GuestExecWire.version, guestBoot: UUID(), effectiveUser: 501, appSession: UUID())
    }

    private func contact(_ session: GuestExecWire.Session?) -> GuestStatusWire.Contact {
        .init(details: nil, exec: .init(session: session), checkedExec: true)
    }
}

struct GuestExecStreamTests {
    @Test func observesPeerClosureWithUnreadData() throws {
        var pair: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        defer { for descriptor in pair { close(descriptor) } }
        let sender = pair[0]
        let receiver = pair[1]
        try #require(GuestSocketIO.prepare(sender) && GuestSocketIO.prepare(receiver))
        let monitor = try #require(GuestSocketIO.EndMonitor(socket: receiver))
        try #require(GuestSocketIO.write([42], on: sender, deadline: .now + .seconds(1)))
        #expect(!monitor.isClosed)
        GuestExecWire.stop(sender)
        #expect(monitor.isClosed)
        #expect(GuestSocketIO.read(count: 1, on: receiver, deadline: .now + .seconds(1)) == [42])
    }
}
