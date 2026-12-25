import Darwin
import Foundation

enum GuestClipboardWire {
    enum Delivery: Equatable, Sendable { case accepted, rejected, unconfirmed }
    enum ReadFailure: UInt8, Sendable {
        case empty = 7
        case unsupported = 8
        case unreadable = 9
        case tooLarge = 10
    }

    enum CopyResult: Equatable, Sendable {
        case copied(String)
        case unavailable(ReadFailure)
        case rejected, unconfirmed
    }

    struct Request: Sendable {
        enum Action: Sendable {
            case write(String)
            case read
            #if DEBUG
                case connectivityProof(String)
            #endif
        }

        let action: Action
        fileprivate let nonce: [UInt8]
    }

    static let port: UInt32 = 51794
    static let maximumBytes = 1_048_576

    private static let magic: [UInt8] = [0x41, 0x56, 0x43, 1]
    private static let writeKind: UInt8 = 1
    private static let accepted: UInt8 = 2
    private static let rejected: UInt8 = 3
    private static let readKind: UInt8 = 4
    private static let textKind: UInt8 = 5
    #if DEBUG
        private static let connectivityProofKind: UInt8 = 6
    #endif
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
        let id = makeNonce()
        let header = frame(writeKind, nonce: id) + encodeLength(bytes.count)
        guard GuestSocketIO.write(header, on: descriptor, deadline: deadline),
            GuestSocketIO.write(Array(bytes), on: descriptor, deadline: deadline),
            let reply = GuestSocketIO.read(count: replyLength, on: descriptor, deadline: deadline)
        else { return .unconfirmed }
        if reply == frame(accepted, nonce: id) { return .accepted }
        return reply == frame(rejected, nonce: id) ? .rejected : .unconfirmed
    }

    static func copy(on descriptor: Int32, until deadline: ContinuousClock.Instant) -> CopyResult {
        expectText(kind: readKind, request: [], on: descriptor, until: deadline)
    }

    #if DEBUG
        static func connectivityProof(mac: String, on descriptor: Int32, until deadline: ContinuousClock.Instant)
            -> CopyResult
        {
            expectText(kind: connectivityProofKind, request: Array(mac.utf8), on: descriptor, until: deadline)
        }
    #endif

    private static func expectText(
        kind: UInt8, request: [UInt8], on descriptor: Int32, until deadline: ContinuousClock.Instant
    ) -> CopyResult {
        let id = makeNonce()
        let header = frame(kind, nonce: id) + encodeLength(request.count)
        guard GuestSocketIO.prepare(descriptor), GuestSocketIO.write(header, on: descriptor, deadline: deadline),
            GuestSocketIO.write(request, on: descriptor, deadline: deadline),
            let reply = GuestSocketIO.read(count: replyLength, on: descriptor, deadline: deadline)
        else { return .unconfirmed }
        if reply == frame(rejected, nonce: id) { return .rejected }
        if kind == readKind, let failure = ReadFailure(rawValue: reply[4]), reply == frame(failure.rawValue, nonce: id)
        {
            return .unavailable(failure)
        }
        guard reply == frame(textKind, nonce: id),
            let length = GuestSocketIO.read(count: 4, on: descriptor, deadline: deadline),
            let text = readText(ofLength: length, on: descriptor, until: deadline)
        else { return .unconfirmed }
        return .copied(text)
    }

    static func receive(on descriptor: Int32, until deadline: ContinuousClock.Instant) -> Request? {
        guard GuestSocketIO.prepare(descriptor),
            let header = GuestSocketIO.read(count: requestLength, on: descriptor, deadline: deadline),
            header.starts(with: magic)
        else { return nil }
        let id = Array(header[5..<replyLength])
        let length = Array(header.suffix(4))
        if header[4] == readKind, length == encodeLength(0) { return Request(action: .read, nonce: id) }
        #if DEBUG
            if header[4] == connectivityProofKind, length == encodeLength(17),
                let mac = readText(ofLength: length, on: descriptor, until: deadline)
            {
                return Request(action: .connectivityProof(mac), nonce: id)
            }
        #endif
        guard header[4] == writeKind, let text = readText(ofLength: length, on: descriptor, until: deadline)
        else { return nil }
        return Request(action: .write(text), nonce: id)
    }

    static func acknowledge(
        _ request: Request, accepted delivered: Bool, on descriptor: Int32, until deadline: ContinuousClock.Instant
    ) -> Bool {
        let reply = frame(delivered ? accepted : rejected, nonce: request.nonce)
        return GuestSocketIO.write(reply, on: descriptor, deadline: deadline)
    }

    static func returnRead(
        _ result: CopyResult, for request: Request, on descriptor: Int32, until deadline: ContinuousClock.Instant
    ) -> Bool {
        switch result {
        case .copied(let text):
            return returnText(text, for: request, on: descriptor, until: deadline)
        case .unavailable(let failure):
            let reply = frame(failure.rawValue, nonce: request.nonce)
            return GuestSocketIO.write(reply, on: descriptor, deadline: deadline)
        case .rejected, .unconfirmed:
            return acknowledge(request, accepted: false, on: descriptor, until: deadline)
        }
    }

    static func returnText(
        _ text: String?, for request: Request, on descriptor: Int32, until deadline: ContinuousClock.Instant
    ) -> Bool {
        guard let bytes = text?.utf8, !bytes.isEmpty, bytes.count <= maximumBytes else {
            return acknowledge(request, accepted: false, on: descriptor, until: deadline)
        }
        let header = frame(textKind, nonce: request.nonce) + encodeLength(bytes.count)
        return GuestSocketIO.write(header, on: descriptor, deadline: deadline)
            && GuestSocketIO.write(Array(bytes), on: descriptor, deadline: deadline)
    }

    private static func readText(
        ofLength length: [UInt8], on descriptor: Int32, until deadline: ContinuousClock.Instant
    ) -> String? {
        let count = length.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard count > 0, count <= maximumBytes,
            let payload = GuestSocketIO.read(count: Int(count), on: descriptor, deadline: deadline)
        else { return nil }
        return String(bytes: payload, encoding: .utf8)
    }

    private static func makeNonce() -> [UInt8] {
        var nonce = UUID().uuid
        return withUnsafeBytes(of: &nonce) { Array($0) }
    }

    private static func encodeLength(_ count: Int) -> [UInt8] {
        var length = UInt32(count).bigEndian
        return withUnsafeBytes(of: &length) { Array($0) }
    }

    private static func frame(_ kind: UInt8, nonce: [UInt8]) -> [UInt8] { magic + [kind] + nonce }
}
