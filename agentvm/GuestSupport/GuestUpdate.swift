import Darwin
import Foundation

enum GuestUpdate {
    static let port: UInt32 = 51810
    static let launchArgument = "--approved-guest-update"

    enum Phase: String, Codable, Sendable {
        case launching, reconnecting, updated, unconfirmed

        var pending: Bool { self == .launching || self == .reconnecting }
    }

    struct Request: Codable, Equatable, Sendable {
        let id: UUID
        let hostBoot: UUID
        let session: GuestShutdown.Session
        let installed: Data
        let offered: Data

        func matches(_ report: GuestBuild.Report) -> Bool {
            report.supportsUpdate && report.session == session && report.installed.identity == installed
                && report.offered?.identity == offered
                && report.offered.map { report.installed.needsUpdate(from: $0) } == true
        }

        func confirms(_ report: GuestBuild.Report) -> Bool {
            report.session.guestBoot == session.guestBoot && report.session.user == session.user
                && report.session.app != session.app && report.installed.identity == offered
        }
    }

    struct Claim: Codable, Sendable {
        let id: UUID
        let guestBoot: UUID
        let user: UInt32
        let installed: Data
        let offered: Data

        func matches(_ request: Request) -> Bool {
            id == request.id && guestBoot == request.session.guestBoot && user == request.session.user
                && installed == request.installed && offered == request.offered
        }

        func approved() -> Bool {
            let descriptor = socket(AF_VSOCK, SOCK_STREAM, 0)
            guard descriptor >= 0 else { return false }
            defer { close(descriptor) }
            let deadline = ContinuousClock.now + .seconds(3)
            return GuestSocketIO.prepare(descriptor)
                && GuestSocketIO.connectToHost(descriptor, port: GuestUpdate.port, deadline: deadline)
                && GuestSocketIO.writeMessage(self, on: descriptor, deadline: deadline)
                && GuestSocketIO.readMessage(UUID.self, on: descriptor, deadline: deadline) == id
        }
    }
}
