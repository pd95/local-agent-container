import AppKit
import Darwin
import Foundation
import Testing

@testable import AgentVM

struct GuestClipboardTests {
    @Test func acceptsOnlyTheHostVirtioPeer() {
        var peer = sockaddr_vm()
        let length = socklen_t(MemoryLayout<sockaddr_vm>.size)
        peer.svm_family = sa_family_t(AF_VSOCK)
        peer.svm_cid = 2
        #expect(GuestClipboardWire.isHost(peer, length: length))
        #expect(!GuestClipboardWire.isHost(peer, length: length - 1))
        peer.svm_cid = 3
        #expect(!GuestClipboardWire.isHost(peer, length: length))
        peer.svm_cid = 2
        peer.svm_family = sa_family_t(AF_UNIX)
        #expect(!GuestClipboardWire.isHost(peer, length: length))
    }

    @Test func deliversExactUnicodeTextWithMatchingAcknowledgement() async throws {
        let sockets = try makePair()
        defer { for socket in sockets { close(socket) } }
        let expected = "Mac clipboard\nΩ 🌱"
        async let send = GuestSocketIO.perform {
            GuestClipboardWire.send(expected, on: sockets[0], until: .now + .seconds(1))
        }
        async let received = GuestSocketIO.perform {
            let deadline = ContinuousClock.now + .seconds(1)
            guard let request = GuestClipboardWire.receive(on: sockets[1], until: deadline),
                case .write(let text) = request.action
            else {
                return nil as String?
            }
            let delivered = GuestClipboardWire.acknowledge(request, accepted: true, on: sockets[1], until: deadline)
            return delivered ? text : nil
        }
        let result = await (send, received)
        #expect(result.0 == .accepted)
        #expect(result.1 == expected)
    }

    @Test func copiesExactUnicodeTextFromTheGuest() async throws {
        let sockets = try makePair()
        defer { for socket in sockets { close(socket) } }
        let expected = "Guest clipboard\nΩ 🌱"
        async let copy = GuestSocketIO.perform { GuestClipboardWire.copy(on: sockets[0], until: .now + .seconds(1)) }
        async let replied = GuestSocketIO.perform {
            let deadline = ContinuousClock.now + .seconds(1)
            guard let request = GuestClipboardWire.receive(on: sockets[1], until: deadline), case .read = request.action
            else { return false }
            return GuestClipboardWire.returnText(expected, for: request, on: sockets[1], until: deadline)
        }
        let results = await (copy, replied)
        #expect(results.1)
        #expect(results.0 == .copied(expected))
    }

    @Test(arguments: [GuestClipboardWire.ReadFailure.empty, .unsupported, .unreadable, .tooLarge])
    func reportsGuestClipboardReadFailure(_ failure: GuestClipboardWire.ReadFailure) async throws {
        let sockets = try makePair()
        defer { for socket in sockets { close(socket) } }
        async let copy = GuestSocketIO.perform { GuestClipboardWire.copy(on: sockets[0], until: .now + .seconds(1)) }
        async let guest = GuestSocketIO.perform {
            let deadline = ContinuousClock.now + .seconds(1)
            guard let request = GuestClipboardWire.receive(on: sockets[1], until: deadline) else { return false }
            return GuestClipboardWire.returnRead(.unavailable(failure), for: request, on: sockets[1], until: deadline)
        }
        let (result, sent) = await (copy, guest)
        #expect(sent)
        #expect(result == .unavailable(failure))
    }

    @Test func rejectsAPullRequestWithAPayload() throws {
        let sockets = try makePair()
        defer { for socket in sockets { close(socket) } }
        let bytes = [UInt8(0x41), 0x56, 0x43, 1, 4] + Array(repeating: 0, count: 16) + [0, 0, 0, 1, 65]
        try #require(GuestSocketIO.write(bytes, on: sockets[0], deadline: .now + .seconds(1)))
        #expect(GuestClipboardWire.receive(on: sockets[1], until: .now + .seconds(1)) == nil)
    }

    @Test(arguments: [false, true])
    func refusesAClipboardReplyWithWrongNonceOrExcessLength(_ wrongNonce: Bool) async throws {
        let sockets = try makePair()
        defer { for socket in sockets { close(socket) } }
        async let copy = GuestSocketIO.perform { GuestClipboardWire.copy(on: sockets[0], until: .now + .seconds(1)) }
        async let reply = GuestSocketIO.perform {
            let deadline = ContinuousClock.now + .seconds(1)
            guard let frame = GuestSocketIO.read(count: 25, on: sockets[1], deadline: deadline) else { return false }
            var header = Array(frame.prefix(21))
            header[4] = 5
            if wrongNonce { header[5] ^= 1 }
            let length: [UInt8] = wrongNonce ? [0, 0, 0, 1, 65] : [0, 16, 0, 1]
            return GuestSocketIO.write(header + length, on: sockets[1], deadline: deadline)
        }
        let results = await (copy, reply)
        #expect(results.1)
        #expect(results.0 == .unconfirmed)
    }

    @MainActor @Test func preservesANewerCopyOnTheMac() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try #require(board.setString("Original", forType: .string))
        let started = board.changeCount
        board.clearContents()
        try #require(board.setString("Newer Mac copy", forType: .string))
        #expect(throws: AgentVMError.self) {
            try GuestClipboardTransfer.replacePasteboard(board, with: "Old VM reply", changeCount: started)
        }
        #expect(board.string(forType: .string) == "Newer Mac copy")
    }

    @Test(arguments: [
        [UInt8(0), 0, 0, 1, 255],
        [UInt8(0), 16, 0, 1],
        [UInt8(0), 0, 0, 2, 65],
    ])
    func rejectsMalformedOversizedAndTruncatedRequests(_ body: [UInt8]) throws {
        let sockets = try makePair()
        defer { for socket in sockets { close(socket) } }
        let bytes = [UInt8(0x41), 0x56, 0x43, 1, 1] + Array(repeating: 0, count: 16) + body
        try #require(GuestSocketIO.write(bytes, on: sockets[0], deadline: .now + .seconds(1)))
        try #require(shutdown(sockets[0], SHUT_WR) == 0)
        #expect(GuestClipboardWire.receive(on: sockets[1], until: .now + .seconds(1)) == nil)
    }

    @Test func rejectsAnAcknowledgementForADifferentTransfer() async throws {
        let sockets = try makePair()
        defer { for socket in sockets { close(socket) } }
        async let send = GuestSocketIO.perform {
            GuestClipboardWire.send("Text", on: sockets[0], until: .now + .seconds(1))
        }
        async let replySent = GuestSocketIO.perform {
            let deadline = ContinuousClock.now + .seconds(1)
            guard let frame = GuestSocketIO.read(count: 29, on: sockets[1], deadline: deadline) else { return false }
            var reply = Array(frame.prefix(21))
            reply[4] = 2
            reply[5] ^= 1
            return GuestSocketIO.write(reply, on: sockets[1], deadline: deadline)
        }
        let result = await (send, replySent)
        #expect(result.1)
        #expect(result.0 == .unconfirmed)
    }

    @Test func boundsSilentRequestsAndMissingAcknowledgements() async throws {
        let sockets = try makePair()
        defer { for socket in sockets { close(socket) } }
        let start = ContinuousClock.now
        #expect(GuestClipboardWire.receive(on: sockets[0], until: start + .milliseconds(50)) == nil)
        #expect(GuestClipboardWire.send("Text", on: sockets[1], until: .now + .milliseconds(50)) == .unconfirmed)
        #expect(start.duration(to: .now) < .seconds(1))
    }

    private func makePair() throws -> [Int32] {
        var sockets: [Int32] = [-1, -1]
        let result = sockets.withUnsafeMutableBufferPointer {
            socketpair(AF_UNIX, SOCK_STREAM, 0, $0.baseAddress)
        }
        try #require(result == 0)
        return sockets
    }
}
