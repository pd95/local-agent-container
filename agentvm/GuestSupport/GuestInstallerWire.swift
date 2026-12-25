import Darwin
import Foundation

enum GuestInstallerWire {
    static let port: UInt32 = 51811
    static let responseLimit = 60_000
    static let directory = GuestDeveloperToolsJob.guestVolume.appending(path: "AgentVM Setup/installers")

    enum Operation: Codable, Sendable {
        case catalog
        case poll
        case inventory([GuestSoftwareInventory.Entry])
        case inventoryFailed
        case prepare(request: UUID, item: String, fromManager: Bool = false)
        case release(request: UUID)
        case finish(request: UUID, version: String?)
    }

    struct Request: Codable, Sendable {
        let session: GuestShutdown.Session
        let operation: Operation
    }

    enum Reply: Codable, Sendable {
        case catalog([GuestInstallerItem])
        case install(request: UUID, item: GuestInstallerItem)
        case refreshInventory
        case ready(GuestDeveloperToolsJob.Media)
        case accepted
        case failed(String)
    }

    struct Progress: Codable, Equatable, Sendable {
        enum Phase: String, Codable, Sendable {
            case waiting, preparing, installing, verifying, complete, failed
        }

        let request: UUID
        let item: String
        var phase: Phase
        var version: String?

        var busy: Bool { phase != .complete && phase != .failed }

        var title: String {
            switch phase {
            case .waiting: "Waiting for Guest…"
            case .preparing: "Preparing installer…"
            case .installing: "Installing in Guest…"
            case .verifying: "Verifying installation…"
            case .complete: "Installed \(version ?? "")"
            case .failed: "Installation unconfirmed. Check Guest before retrying."
            }
        }
    }

    static func send(_ operation: Operation, session: GuestShutdown.Session) async throws -> Reply {
        let request = Request(session: session, operation: operation)
        let response = await GuestSocketIO.perform {
            let socketFD = socket(AF_VSOCK, SOCK_STREAM, 0)
            guard socketFD >= 0 else { return nil as Reply? }
            defer { close(socketFD) }
            let deadline = ContinuousClock.now + .seconds(90)
            guard GuestSocketIO.prepare(socketFD),
                GuestSocketIO.connectToHost(socketFD, port: port, deadline: deadline),
                GuestSocketIO.writeMessage(request, on: socketFD, deadline: deadline, limit: responseLimit)
            else { return nil }
            return GuestSocketIO.readMessage(Reply.self, on: socketFD, deadline: deadline, limit: responseLimit)
        }
        guard let response else { throw GuestDeveloperToolsError("The Mac installer library is unavailable.") }
        if case .failed(let message) = response { throw GuestDeveloperToolsError(message) }
        return response
    }
}
