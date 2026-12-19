import Darwin
import Foundation

enum GuestStatusWire {
    struct Contact: Equatable, Sendable {
        let details: GuestDetails?
    }

    static let port: UInt32 = 51793
    static let leaseDuration: TimeInterval = 5
    private static let detailsMaximumBytes = 1024

    private enum Message: UInt8 {
        case challenge = 1
        case reply
        case acknowledgement
        case detailsRequest
        case detailsResponse
    }

    static func withSocketIO(_ operation: @escaping @Sendable () -> Bool) async -> Bool {
        await GuestSocketIO.perform(operation)
    }

    static func probeHost(details: @escaping () -> GuestDetails) -> Bool {
        let descriptor = socket(AF_VSOCK, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        let deadline = ContinuousClock.now + .seconds(1)
        guard GuestSocketIO.prepare(descriptor), connectToHost(descriptor, deadline: deadline) else { return false }
        return respond(on: descriptor, deadline: deadline, details: details)
    }

    static func checkGuest(on descriptor: Int32, requestDetails: Bool = false, nonce: UUID = UUID()) -> Contact? {
        let deadline = ContinuousClock.now + .seconds(1)
        var uuid = nonce.uuid
        let bytes = withUnsafeBytes(of: &uuid) { Array($0) }
        guard GuestSocketIO.prepare(descriptor),
            GuestSocketIO.write(message(.challenge, bytes), on: descriptor, deadline: deadline),
            GuestSocketIO.read(count: 20, on: descriptor, deadline: deadline) == message(.reply, bytes),
            GuestSocketIO.write(message(.acknowledgement, bytes), on: descriptor, deadline: deadline)
        else { return nil }
        return Contact(details: requestDetails ? readDetails(on: descriptor, nonce: bytes) : nil)
    }

    static func respond(
        on descriptor: Int32, deadline: ContinuousClock.Instant, details: (() -> GuestDetails)? = nil
    ) -> Bool {
        guard GuestSocketIO.prepare(descriptor),
            let challenge = GuestSocketIO.read(count: 20, on: descriptor, deadline: deadline)
        else { return false }
        let nonce = Array(challenge.dropFirst(4))
        guard challenge == message(.challenge, nonce),
            GuestSocketIO.write(message(.reply, nonce), on: descriptor, deadline: deadline),
            GuestSocketIO.read(count: 20, on: descriptor, deadline: deadline) == message(.acknowledgement, nonce)
        else { return false }
        if let details { sendDetails(on: descriptor, nonce: nonce, collect: details) }
        return true
    }

    private static func readDetails(on descriptor: Int32, nonce: [UInt8]) -> GuestDetails? {
        let deadline = ContinuousClock.now + .seconds(1)
        guard GuestSocketIO.write(message(.detailsRequest, nonce), on: descriptor, deadline: deadline),
            let header = GuestSocketIO.read(count: 22, on: descriptor, deadline: deadline),
            Array(header.prefix(20)) == message(.detailsResponse, nonce)
        else { return nil }
        let length = Int(header[20]) << 8 | Int(header[21])
        guard (1...detailsMaximumBytes).contains(length),
            let body = GuestSocketIO.read(count: length, on: descriptor, deadline: deadline),
            let report = try? JSONDecoder().decode(GuestDetails.self, from: Data(body)), report.isValid
        else { return nil }
        return report
    }

    private static func sendDetails(on descriptor: Int32, nonce: [UInt8], collect: () -> GuestDetails) {
        let deadline = ContinuousClock.now + .seconds(1)
        let request = message(.detailsRequest, nonce)
        guard GuestSocketIO.read(count: 20, on: descriptor, deadline: deadline) == request else { return }
        let report = collect()
        guard report.isValid, let body = try? JSONEncoder().encode(report), body.count <= detailsMaximumBytes else {
            return
        }
        let length = [UInt8(body.count >> 8), UInt8(truncatingIfNeeded: body.count)]
        let response = message(.detailsResponse, nonce) + length + Array(body)
        _ = GuestSocketIO.write(response, on: descriptor, deadline: deadline)
    }

    private static func message(_ kind: Message, _ nonce: [UInt8]) -> [UInt8] {
        [0x41, 0x56, 1, kind.rawValue] + nonce
    }

    private static func connectToHost(_ descriptor: Int32, deadline: ContinuousClock.Instant) -> Bool {
        var address = sockaddr_vm()
        address.svm_len = UInt8(MemoryLayout<sockaddr_vm>.size)
        address.svm_family = sa_family_t(AF_VSOCK)
        address.svm_cid = 2
        address.svm_port = port
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_vm>.size))
            }
        }
        if result == 0 { return true }
        guard errno == EINPROGRESS || errno == EINTR else { return false }
        guard GuestSocketIO.ready(descriptor, for: POLLOUT, deadline: deadline) else { return false }
        var status: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        return getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &status, &length) == 0 && status == 0
    }
}
