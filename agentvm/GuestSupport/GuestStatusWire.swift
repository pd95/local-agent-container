import Darwin
import Dispatch
import Foundation

enum GuestStatusWire {
    static let port: UInt32 = 51793
    static let leaseDuration: TimeInterval = 5

    private enum Message: UInt8 {
        case challenge = 1
        case reply
        case acknowledgement
    }

    static func withSocketIO(_ operation: @escaping @Sendable () -> Bool) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: operation())
            }
        }
    }

    static func probeHost() -> Bool {
        let descriptor = socket(AF_VSOCK, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        let deadline = ContinuousClock.now + .seconds(1)
        guard prepare(descriptor), connectToHost(descriptor, deadline: deadline) else { return false }
        return respond(on: descriptor, deadline: deadline)
    }

    static func checkGuest(on descriptor: Int32, nonce: UUID = UUID()) -> Bool {
        let deadline = ContinuousClock.now + .seconds(1)
        var uuid = nonce.uuid
        let bytes = withUnsafeBytes(of: &uuid) { Array($0) }
        return prepare(descriptor)
            && write(message(.challenge, bytes), on: descriptor, deadline: deadline)
            && read(on: descriptor, deadline: deadline) == message(.reply, bytes)
            && write(message(.acknowledgement, bytes), on: descriptor, deadline: deadline)
    }

    static func respond(on descriptor: Int32, deadline: ContinuousClock.Instant) -> Bool {
        guard prepare(descriptor), let challenge = read(on: descriptor, deadline: deadline) else { return false }
        let nonce = Array(challenge.dropFirst(4))
        guard challenge == message(.challenge, nonce) else { return false }
        return write(message(.reply, nonce), on: descriptor, deadline: deadline)
            && read(on: descriptor, deadline: deadline) == message(.acknowledgement, nonce)
    }

    private static func message(_ kind: Message, _ nonce: [UInt8]) -> [UInt8] {
        [0x41, 0x56, 1, kind.rawValue] + nonce
    }

    private static func prepare(_ descriptor: Int32) -> Bool {
        var enabled: Int32 = 1
        let flags = fcntl(descriptor, F_GETFL)
        return flags >= 0 && fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0
            && setsockopt(
                descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0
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
        guard ready(descriptor, for: POLLOUT, deadline: deadline) else { return false }
        var status: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        return getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &status, &length) == 0 && status == 0
    }

    private static func read(on descriptor: Int32, deadline: ContinuousClock.Instant) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: 20)
        var offset = 0
        while offset < bytes.count, ready(descriptor, for: POLLIN, deadline: deadline) {
            let count = bytes.withUnsafeMutableBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return 0 }
                return recv(descriptor, base.advanced(by: offset), buffer.count - offset, 0)
            }
            if count > 0 {
                offset += count
            } else if count == 0 || !tryAgain {
                return nil
            }
        }
        return offset == bytes.count ? bytes : nil
    }

    private static func write(_ bytes: [UInt8], on descriptor: Int32, deadline: ContinuousClock.Instant) -> Bool {
        var offset = 0
        while offset < bytes.count, ready(descriptor, for: POLLOUT, deadline: deadline) {
            let count = bytes.withUnsafeBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return 0 }
                return send(descriptor, base.advanced(by: offset), buffer.count - offset, 0)
            }
            if count > 0 {
                offset += count
            } else if count == 0 || !tryAgain {
                return false
            }
        }
        return offset == bytes.count
    }

    private static var tryAgain: Bool { errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK }

    private static func ready(_ descriptor: Int32, for events: Int32, deadline: ContinuousClock.Instant) -> Bool {
        var request = pollfd(fd: descriptor, events: Int16(events), revents: 0)
        while ContinuousClock.now < deadline {
            let remaining = ContinuousClock.now.duration(to: deadline).components
            let milliseconds = remaining.seconds * 1000 + remaining.attoseconds / 1_000_000_000_000_000
            let result = poll(&request, 1, Int32(max(1, milliseconds)))
            if result > 0 { return request.revents & Int16(events) != 0 }
            if result < 0, errno != EINTR { return false }
        }
        return false
    }
}
