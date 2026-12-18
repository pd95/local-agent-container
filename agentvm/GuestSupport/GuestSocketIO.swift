import Darwin
import Dispatch
import Foundation

enum GuestSocketIO {
    static func perform<Value: Sendable>(_ operation: @escaping @Sendable () -> Value) async -> Value {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: operation())
            }
        }
    }

    static func prepare(_ descriptor: Int32) -> Bool {
        var enabled: Int32 = 1
        let flags = fcntl(descriptor, F_GETFL)
        return flags >= 0 && fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0
            && setsockopt(
                descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0
    }

    static func read(count: Int, on descriptor: Int32, deadline: ContinuousClock.Instant) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: count)
        var offset = 0
        while offset < bytes.count, ready(descriptor, for: POLLIN, deadline: deadline) {
            let received = bytes.withUnsafeMutableBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return 0 }
                return recv(descriptor, base.advanced(by: offset), buffer.count - offset, 0)
            }
            if received > 0 {
                offset += received
            } else if received == 0 || !tryAgain {
                return nil
            }
        }
        return offset == bytes.count ? bytes : nil
    }

    static func write(_ bytes: [UInt8], on descriptor: Int32, deadline: ContinuousClock.Instant) -> Bool {
        var offset = 0
        while offset < bytes.count, ready(descriptor, for: POLLOUT, deadline: deadline) {
            let sent = bytes.withUnsafeBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return 0 }
                return send(descriptor, base.advanced(by: offset), buffer.count - offset, 0)
            }
            if sent > 0 {
                offset += sent
            } else if sent == 0 || !tryAgain {
                return false
            }
        }
        return offset == bytes.count
    }

    private static var tryAgain: Bool { errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK }

    static func ready(_ descriptor: Int32, for events: Int32, deadline: ContinuousClock.Instant) -> Bool {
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
