import Darwin
import Foundation
import Testing

@testable import AgentVM

struct GuestStatusTests {
    @Test func expiresGuestStatusIndependentlyOfNetworking() {
        let boot = VMBoot(id: UUID(), networkConnected: false, lastGuestContact: 100)
        #expect(boot.guestIsConnected(at: 101))
        #expect(!boot.guestIsConnected(at: 106))
        #expect(!boot.guestIsConnected(at: 99))
        #expect(!VMBoot(id: UUID(), networkConnected: true).guestIsConnected(at: 101))
    }

    @Test func confirmsBothSidesOfTheExchange() async throws {
        let sockets = try makeSocketPair()
        defer { for socket in sockets { close(socket) } }
        async let host = GuestStatusWire.withSocketIO { GuestStatusWire.checkGuest(on: sockets[0]) }
        async let guest = GuestStatusWire.withSocketIO {
            GuestStatusWire.respond(on: sockets[1], deadline: .now + .seconds(1))
        }
        let results = await (host, guest)
        #expect(results.0)
        #expect(results.1)
    }

    @Test func rejectsAnUnknownProtocolVersion() throws {
        let sockets = try makeSocketPair()
        defer { for socket in sockets { close(socket) } }
        let bytes = [UInt8(0x41), 0x56, 2, 1] + Array(repeating: 0, count: 16)
        let sent = bytes.withUnsafeBufferPointer { Darwin.send(sockets[0], $0.baseAddress, $0.count, 0) }
        try #require(sent == bytes.count)
        #expect(!GuestStatusWire.respond(on: sockets[1], deadline: .now + .seconds(1)))
    }

    @Test func boundsSilentAndTruncatedConnections() throws {
        let sockets = try makeSocketPair()
        defer { for socket in sockets { close(socket) } }
        let started = ContinuousClock.now
        #expect(!GuestStatusWire.respond(on: sockets[1], deadline: started + .milliseconds(75)))
        #expect(started.duration(to: .now) < .seconds(1))
        var byte = UInt8(0x41)
        try #require(Darwin.send(sockets[0], &byte, 1, 0) == 1)
        try #require(shutdown(sockets[0], SHUT_WR) == 0)
        #expect(!GuestStatusWire.respond(on: sockets[1], deadline: .now + .seconds(1)))
    }

    private func makeSocketPair() throws -> [Int32] {
        var sockets: [Int32] = [-1, -1]
        let result = sockets.withUnsafeMutableBufferPointer {
            socketpair(AF_UNIX, SOCK_STREAM, 0, $0.baseAddress)
        }
        try #require(result == 0)
        return sockets
    }
}
