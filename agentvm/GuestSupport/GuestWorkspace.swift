import Foundation

enum GuestWorkspace {
    static let limit = 64
    static let maximumBytes = 48 * 1024

    struct Project: Codable, Equatable, Sendable {
        let id: UUID
        let name: String
        var connection: UUID?

        var backing: UUID { connection ?? id }
        var mountName: String { "AgentVM Project " + backing.uuidString }
        var target: String { GuestSharedFiles.volume.path + "/" + mountName }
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
        var retired: [Project]?
        var reveal: UUID?

        var revealProject: Project? {
            guard let reveal else { return nil }
            return projects.first { $0.connection == reveal }
        }

        var valid: Bool {
            session.user != 0 && projects.count <= limit && projects.allSatisfy(\.valid)
                && (reveal == nil || revealProject != nil)
                && Set(projects.map(\.backing)).count == projects.count
                && (retired?.count ?? 0) <= limit && (retired ?? []).allSatisfy(\.valid)
                && Set(projects.map(\.backing)).isDisjoint(with: (retired ?? []).map(\.backing))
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
        var cleaned: [UUID]?
        var opened: Bool?

        func matches(_ request: Request) -> Bool {
            boot == request.boot && session == request.session && revision == request.revision
                && Set(states.keys) == Set(request.projects.map(\.id))
                && (opened == nil || request.revealProject.map { states[$0.id] == .ready } == true)
                && (cleaned?.count ?? 0) <= limit
                && Set(cleaned ?? []).isSubset(of: (request.retired ?? []).map(\.backing))
                && root.hasPrefix("/") && root.hasSuffix("/workspace") && root.utf8.count < 1024
                && !root.contains("//")
                && root.rangeOfCharacter(from: .controlCharacters) == nil
                && !root.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
        }
    }
}
