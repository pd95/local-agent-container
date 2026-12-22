import Darwin
import Foundation

enum GuestExecWire {
    static let port: UInt32 = 51801
    static let version = 1
    static let chunkSize = 16_384

    struct Session: Codable, Equatable, Sendable {
        let version: Int
        let guestBoot: UUID
        let effectiveUser: UInt32
        let appSession: UUID
    }

    struct Capability: Codable, Equatable, Sendable {
        let session: Session?
    }

    struct TerminalSize: Codable, Equatable, Sendable {
        let rows: UInt16
        let columns: UInt16

        init(_ size: winsize) {
            rows = size.ws_row
            columns = size.ws_col
        }

        var window: winsize {
            winsize(ws_row: rows, ws_col: columns, ws_xpixel: 0, ws_ypixel: 0)
        }
    }

    struct Command: Codable, Sendable {
        let arguments: [String]
        let terminal: TerminalSize?
        let terminalType: String?

        var isValid: Bool {
            (terminal != nil || !arguments.isEmpty) && arguments.count <= 256
                && arguments.first != ""
                && arguments.allSatisfy { !$0.utf8.contains(0) }
                && (terminalType.map { $0.utf8.count <= 128 && !$0.utf8.contains(0) } ?? true)
        }
    }

    enum Kind: UInt8 {
        case input = 1
        case inputEnd
        case resize
        case output
        case errorOutput
        case exit
        case failure
    }

    struct Failure: LocalizedError {
        let errorDescription: String?

        init(_ message: String) { errorDescription = message }
    }

    static func send(_ kind: Kind, _ bytes: [UInt8] = [], to descriptor: Int32) throws {
        guard bytes.count <= chunkSize,
            GuestSocketIO.write(
                [kind.rawValue, UInt8(bytes.count >> 8), UInt8(truncatingIfNeeded: bytes.count)] + bytes,
                on: descriptor, deadline: .now + .seconds(30))
        else { throw Failure("The command stream stopped accepting data.") }
    }

    static func receive(from descriptor: Int32, isOpen: () -> Bool = { true }) throws -> (Kind, [UInt8]) {
        var event = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        while true {
            guard isOpen() else { throw Failure("The command stream closed.") }
            let count = poll(&event, 1, 100)
            if count > 0 { break }
            if count < 0 && errno != EINTR { throw Failure("Could not read the command stream.") }
        }
        let deadline = ContinuousClock.now + .seconds(30)
        guard let header = GuestSocketIO.read(count: 3, on: descriptor, deadline: deadline),
            let kind = Kind(rawValue: header[0])
        else { throw Failure("The command stream disconnected.") }
        let size = Int(header[1]) * 256 + Int(header[2])
        guard size <= chunkSize, let bytes = GuestSocketIO.read(count: size, on: descriptor, deadline: deadline) else {
            throw Failure("Received an invalid command frame.")
        }
        return (kind, bytes)
    }

    static func stop(_ descriptor: Int32) { _ = shutdown(descriptor, SHUT_RDWR) }

    static func readChunk(from descriptor: Int32) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: chunkSize)
        while true {
            let count = bytes.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
            if count >= 0 { return Array(bytes.prefix(count)) }
            if errno != EINTR { throw Failure("Could not read command I/O (errno \(errno)).") }
        }
    }

    static func writeAll(_ bytes: [UInt8], to descriptor: Int32) throws {
        var offset = 0
        while offset < bytes.count {
            let count = bytes.withUnsafeBytes {
                write(descriptor, $0.baseAddress?.advanced(by: offset), $0.count - offset)
            }
            if count > 0 {
                offset += count
            } else if count == 0 || errno != EINTR {
                throw Failure("Could not write command I/O (errno \(errno)).")
            }
        }
    }
}
