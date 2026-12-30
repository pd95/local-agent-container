import Foundation

enum GuestWorkspace {
    static let limit = 64
    static let maximumBytes = 48 * 1024

    struct Project: Codable, Equatable, Sendable {
        let id: UUID
        let name: String

        var mountName: String { "AgentVM Project " + id.uuidString }
        var target: String { GuestDeveloperToolsJob.guestVolume.path + "/" + mountName }
        var valid: Bool {
            !name.isEmpty && name.utf8.count <= 255 && name != "." && name != ".."
                && name == name.trimmingCharacters(in: .whitespacesAndNewlines)
                && !name.contains("/") && !name.contains(":")
                && name.rangeOfCharacter(from: .controlCharacters) == nil
        }
    }

    struct Request: Codable, Equatable, Sendable {
        let boot: UUID
        let session: GuestShutdown.Session
        let revision: UUID
        let projects: [Project]

        var valid: Bool {
            session.user != 0 && projects.count <= limit && projects.allSatisfy(\.valid)
                && Set(projects.map(\.id)).count == projects.count
                && Set(projects.map { $0.name.precomposedStringWithCanonicalMapping.lowercased() }).count
                    == projects.count
        }
    }

    enum State: String, Codable, Sendable {
        case ready, collision, unavailable, blocked
    }

    struct Report: Codable, Equatable, Sendable {
        let boot: UUID
        let session: GuestShutdown.Session
        let revision: UUID
        let root: String
        let states: [UUID: State]

        func matches(_ request: Request) -> Bool {
            boot == request.boot && session == request.session && revision == request.revision
                && Set(states.keys) == Set(request.projects.map(\.id))
                && root.hasPrefix("/") && root.hasSuffix("/workspace") && root.utf8.count < 1024
                && !root.contains("//")
                && root.rangeOfCharacter(from: .controlCharacters) == nil
                && !root.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
        }
    }
}
