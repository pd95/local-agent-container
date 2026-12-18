import Darwin
import Foundation

enum GuestClipboardWire {
    enum Delivery: Equatable, Sendable { case accepted, rejected, unconfirmed }

    struct Request: Sendable {
        let text: String
        fileprivate let nonce: [UInt8]
    }

    static let port: UInt32 = 51794
    static let maximumBytes = 1_048_576

    private static let magic: [UInt8] = [0x41, 0x56, 0x43, 1]
    private static let requestKind: UInt8 = 1
    private static let accepted: UInt8 = 2
    private static let rejected: UInt8 = 3
    private static let replyLength = 21
    private static let requestLength = 25

    static func isHost(_ peer: sockaddr_vm, length: socklen_t) -> Bool {
        length == MemoryLayout<sockaddr_vm>.size && peer.svm_family == sa_family_t(AF_VSOCK) && peer.svm_cid == 2
    }

    static func send(_ text: String, on descriptor: Int32, until deadline: ContinuousClock.Instant) -> Delivery {
        let bytes = text.utf8
        guard !bytes.isEmpty, bytes.count <= maximumBytes, GuestSocketIO.prepare(descriptor) else {
            return .unconfirmed
        }
        var nonce = UUID().uuid
        let id = withUnsafeBytes(of: &nonce) { Array($0) }
        var length = UInt32(bytes.count).bigEndian
        let header = frame(requestKind, nonce: id) + withUnsafeBytes(of: &length) { Array($0) }
        guard GuestSocketIO.write(header, on: descriptor, deadline: deadline),
            GuestSocketIO.write(Array(bytes), on: descriptor, deadline: deadline),
            let reply = GuestSocketIO.read(count: replyLength, on: descriptor, deadline: deadline)
        else { return .unconfirmed }
        if reply == frame(accepted, nonce: id) { return .accepted }
        return reply == frame(rejected, nonce: id) ? .rejected : .unconfirmed
    }

    static func receive(on descriptor: Int32, until deadline: ContinuousClock.Instant) -> Request? {
        guard GuestSocketIO.prepare(descriptor),
            let header = GuestSocketIO.read(count: requestLength, on: descriptor, deadline: deadline),
            header.starts(with: magic), header[4] == requestKind
        else { return nil }
        let length = header.suffix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard length > 0, length <= maximumBytes,
            let payload = GuestSocketIO.read(count: Int(length), on: descriptor, deadline: deadline),
            let text = String(bytes: payload, encoding: .utf8)
        else { return nil }
        return Request(text: text, nonce: Array(header[5..<replyLength]))
    }

    static func acknowledge(
        _ request: Request, accepted delivered: Bool, on descriptor: Int32, until deadline: ContinuousClock.Instant
    ) -> Bool {
        let reply = frame(delivered ? accepted : rejected, nonce: request.nonce)
        return GuestSocketIO.write(reply, on: descriptor, deadline: deadline)
    }

    private static func frame(_ kind: UInt8, nonce: [UInt8]) -> [UInt8] { magic + [kind] + nonce }
}
