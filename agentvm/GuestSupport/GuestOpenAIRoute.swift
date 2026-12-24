import Darwin
import Dispatch
import Foundation
import Synchronization

enum GuestOpenAIRoute {
    static let port: UInt32 = 51830
    static let sharedVersion = 5
    static let foregroundVersion = 6
    static let profileName = "agentvm-chatgpt"
    static let profileFile = "\(profileName).config.toml"
    static let serviceDirectory = ".codex/agentvm-chatgpt"
    static let sharedSocket = "\(serviceDirectory)/app-server.sock"
    static let launchArgument = "--openai-codex"
    static let authArgument = "--openai-route-auth"
    static let maximumRequestBytes = 8 * 1024 * 1024

    struct Grant: Codable, Equatable, Sendable {
        let capability: UUID
        let socket: String
    }

    struct SharedGrant: Codable, Sendable {
        let registration: UUID
        let capability: UUID
        let instance: UUID
        var foregroundModel: String?
    }

    enum SharedReply: Codable, Sendable {
        case ready
        case foregroundReady(String)
        case failed(String)
    }

    static func supportsShared(version: Int?) -> Bool {
        version == sharedVersion || version == foregroundVersion
    }

    static func provider(for registration: UUID) -> String {
        "agentvm_chatgpt_\(registration.uuidString.lowercased())"
    }

    struct Reply: Codable, Sendable {
        let status: Int
        var code: String?
        var param: String?
        var requestID: String?
    }

    static func readBody(on fd: Int32, until deadline: ContinuousClock.Instant) -> Data? {
        guard let header = GuestSocketIO.read(count: 4, on: fd, deadline: deadline) else { return nil }
        let count = header.reduce(0) { ($0 << 8) + Int($1) }
        guard (1...maximumRequestBytes).contains(count),
            let body = GuestSocketIO.read(count: count, on: fd, deadline: deadline)
        else { return nil }
        return Data(body)
    }

    static func configure(_ fd: Int32) -> Bool {
        GuestSocketIO.prepare(fd) && fcntl(fd, F_SETFD, FD_CLOEXEC) == 0
    }

    static func bridge(_ first: Int32, _ second: Int32) {
        let state = BridgeState()
        let directions = DispatchGroup()
        let isOpen: @Sendable () -> Bool = { state.stopped.withLock { !$0 } }
        let fail: @Sendable () -> Void = {
            state.stopped.withLock { $0 = true }
            GuestExecWire.stop(first)
            GuestExecWire.stop(second)
        }
        directions.enter()
        Thread.detachNewThread {
            defer { directions.leave() }
            if !pump(first, to: second, whileOpen: isOpen) { fail() }
        }
        if !pump(second, to: first, whileOpen: isOpen) { fail() }
        directions.wait()
    }

    private final class BridgeState: Sendable {
        let stopped = Mutex(false)
    }

    // Deliver a clean final buffer even if the source has already closed its write side.
    private static func pump(_ source: Int32, to destination: Int32, whileOpen: () -> Bool) -> Bool {
        var event = pollfd(fd: source, events: Int16(POLLIN), revents: 0)
        var buffer = [UInt8](repeating: 0, count: GuestExecWire.chunkSize)
        while whileOpen() {
            let ready = poll(&event, 1, 100)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            guard ready > 0 else { return false }
            let count = buffer.withUnsafeMutableBytes { recv(source, $0.baseAddress, $0.count, 0) }
            if count < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) { continue }
            if count == 0 {
                _ = shutdown(destination, SHUT_WR)
                return true
            }
            guard count > 0, GuestSocketIO.write(Array(buffer.prefix(count)), on: destination, whileOpen: whileOpen)
            else { return false }
        }
        return false
    }
}
