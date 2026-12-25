import Darwin
import Foundation
import Testing

@testable import AgentVM

struct VMGuestCommandSessionTests {
    @Test func execReportsRevocationBeforeOpeningTheRunnerSocket() async throws {
        let record = VMRecord(
            id: UUID(), name: "Proof", release: "27.3", build: "proof", diskGiB: 80, cpuCount: 4, memoryGiB: 8)
        let runtime = VMRuntime(library: VMLibrary(root: FileManager.default.temporaryDirectory), record: record)
        var boot = VMBoot(id: UUID(), networkConnected: false)
        boot.guestCommandReadiness = .revoked
        boot.guestCommandSocket = "unused"
        let request = try GuestExecRequest(["--", "/usr/bin/true"][...])
        do {
            _ = try await VMGuestCommandClient.run(request, in: runtime, boot: boot)
            Issue.record("Exec accepted an ended command session.")
        } catch {
            #expect(error.localizedDescription == VMGuestCommandReadiness.recovery)
        }
    }

    @MainActor
    @Test(arguments: [["--online"], ["--online", "--serve"]])
    func codexChecksCommandAccessBeforeOpeningAnAccount(options: [String]) async {
        let record = VMRecord(
            id: UUID(), name: "Proof", release: "27.3", build: "proof", diskGiB: 80, cpuCount: 4, memoryGiB: 8)
        let runtime = VMRuntime(library: VMLibrary(root: FileManager.default.temporaryDirectory), record: record)
        var boot = VMBoot(id: UUID(), networkConnected: false)
        for readiness: VMGuestCommandReadiness? in [.revoked, .unsupported, .waiting, nil] {
            boot.guestCommandReadiness = readiness
            boot.guestCommandSocket = readiness == nil ? nil : "unused"
            do {
                _ = try await VMGuestCodexClient.run(options[...], in: runtime, boot: boot) { _ in
                    throw AgentVMError("Unexpected account request")
                }
                Issue.record("Codex opened a route without command access.")
            } catch {
                let message = error.localizedDescription
                switch readiness {
                case .revoked: #expect(message == VMGuestCommandReadiness.recovery)
                case .unsupported: #expect(message.contains("Update AgentVM-Guest"))
                case .waiting: #expect(message.contains("Wait for AgentVM-Guest"))
                case nil: #expect(message.contains("--allow-exec"))
                case .ready: Issue.record("Unexpected readiness")
                }
            }
        }
    }

    @MainActor
    @Test func codexDistinguishesRevocationDuringConnectionFromOtherRelayFailures() {
        #expect(VMGuestCodexClient.relayFailure(.revoked)?.message == VMGuestCommandReadiness.recovery)
        #expect(VMGuestCodexClient.relayFailure(.ready) == nil)
        #expect(VMGuestCodexClient.relayFailure(.busy)?.message.contains("already has a relay") == true)
        #expect(VMGuestCodexClient.relayFailure(.unsupported)?.message.contains("Update AgentVM-Guest") == true)
        #expect(VMGuestCodexClient.relayFailure(.relayUnavailable)?.message != VMGuestCommandReadiness.recovery)
        #expect(VMGuestCodexClient.relayFailure(.waiting)?.message != VMGuestCommandReadiness.recovery)
    }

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

    @Test func pinsOnlyTheVerifiedReplacementSession() {
        let expected = identity()
        var access = VMGuestCommandSession()
        access.requiredSession = expected
        var wrong = VMGuestCommandSession()
        wrong.requiredSession = expected
        wrong.observe(contact(identity()), at: .now)
        #expect(wrong.readiness == .revoked && wrong.pinned == nil)
        wrong.observe(contact(expected), at: .now)
        #expect(wrong.readiness == .revoked && wrong.pinned == nil)
        access.observe(contact(expected), at: .now)
        #expect(access.readiness == .ready && access.pinned == expected)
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
