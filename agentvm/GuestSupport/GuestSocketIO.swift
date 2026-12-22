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

    static func connectToHost(_ descriptor: Int32, port: UInt32, deadline: ContinuousClock.Instant) -> Bool {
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
        guard errno == EINPROGRESS || errno == EINTR, ready(descriptor, for: POLLOUT, deadline: deadline) else {
            return false
        }
        var status: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        return getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &status, &length) == 0 && status == 0
    }

    static func read(count: Int, on descriptor: Int32, deadline: ContinuousClock.Instant) -> [UInt8]? {
        read(count: count, on: descriptor, wait: { ready(descriptor, for: POLLIN, deadline: deadline) })
    }

    static func read(count: Int, on descriptor: Int32, whileOpen isOpen: () -> Bool) -> [UInt8]? {
        read(count: count, on: descriptor, wait: { ready(descriptor, for: POLLIN, whileOpen: isOpen) })
    }

    private static func read(count: Int, on descriptor: Int32, wait: () -> Bool) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: count)
        var offset = 0
        while offset < bytes.count, wait() {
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
        write(bytes, on: descriptor, wait: { ready(descriptor, for: POLLOUT, deadline: deadline) })
    }

    static func write(_ bytes: [UInt8], on descriptor: Int32, whileOpen isOpen: () -> Bool) -> Bool {
        write(bytes, on: descriptor, wait: { ready(descriptor, for: POLLOUT, whileOpen: isOpen) })
    }

    private static func write(_ bytes: [UInt8], on descriptor: Int32, wait: () -> Bool) -> Bool {
        var offset = 0
        while offset < bytes.count, wait() {
            let sent = bytes.withUnsafeBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return 0 }
                return send(descriptor, base.advanced(by: offset), buffer.count - offset, 0)
            }
            if sent > 0 {
                offset += sent
            } else if sent == 0 || !tryAgain {
                return false
            } else if errno != EINTR {
                // Virtio can report writable before the peer grants enough credit for this send.
                usleep(1_000)
            }
        }
        return offset == bytes.count
    }

    static func readMessage<Value: Decodable>(
        _ type: Value.Type, on descriptor: Int32, deadline: ContinuousClock.Instant, limit: Int = 2048
    ) -> Value? {
        guard let header = read(count: 2, on: descriptor, deadline: deadline) else { return nil }
        let count = Int(header[0]) * 256 + Int(header[1])
        guard (1...limit).contains(count), let body = read(count: count, on: descriptor, deadline: deadline) else {
            return nil
        }
        return try? JSONDecoder().decode(type, from: Data(body))
    }

    static func writeMessage<Value: Encodable>(
        _ value: Value, on descriptor: Int32, deadline: ContinuousClock.Instant, limit: Int = 2048
    ) -> Bool {
        guard let body = try? JSONEncoder().encode(value), (1...min(limit, Int(UInt16.max))).contains(body.count)
        else { return false }
        let header = [UInt8(body.count / 256), UInt8(body.count % 256)]
        return write(header + body, on: descriptor, deadline: deadline)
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

    private static func ready(_ descriptor: Int32, for events: Int32, whileOpen isOpen: () -> Bool) -> Bool {
        var request = pollfd(fd: descriptor, events: Int16(events), revents: 0)
        while isOpen() {
            let result = poll(&request, 1, 100)
            if result > 0 { return request.revents & Int16(events) != 0 }
            if result < 0, errno != EINTR { return false }
        }
        return false
    }

    // A socket can report EOF while it still has unread data. Watching for EOF
    // independently lets a blocked writer detect disconnect without reading ahead.
    final class EndMonitor: @unchecked Sendable {
        private let queue: Int32
        private let lock = NSLock()
        private var ended = false

        init?(socket: Int32) {
            let queue = kqueue()
            guard queue >= 0 else { return nil }
            var change = kevent(
                ident: UInt(socket), filter: Int16(EVFILT_READ), flags: UInt16(EV_ADD | EV_CLEAR), fflags: 0,
                data: 0, udata: nil)
            guard fcntl(queue, F_SETFD, FD_CLOEXEC) == 0,
                kevent(queue, &change, 1, nil, 0, nil) == 0
            else {
                close(queue)
                return nil
            }
            self.queue = queue
        }

        deinit { close(queue) }

        var isClosed: Bool {
            lock.withLock {
                guard !ended else { return true }
                var event = kevent()
                var immediate = timespec()
                let count = kevent(queue, nil, 0, &event, 1, &immediate)
                if count > 0 {
                    ended = event.flags & UInt16(EV_EOF | EV_ERROR) != 0
                } else if count < 0, errno != EINTR {
                    ended = true
                }
                return ended
            }
        }
    }
}
