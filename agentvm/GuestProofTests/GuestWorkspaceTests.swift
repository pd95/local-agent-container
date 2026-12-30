import Darwin
import Foundation
import Testing

@testable import AgentVM

struct GuestWorkspaceTests {
    private func exercise(_ body: (URL, GuestWorkspaceLinks) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let links = GuestWorkspaceLinks(
            home: root, preferences: preferences, visible: { [] }, verify: { _ in true })
        try body(root.appending(path: "workspace"), links)
    }

    private func request(_ projects: [GuestWorkspace.Project]) -> GuestWorkspace.Request {
        .init(
            boot: UUID(), session: .init(guestBoot: UUID(), user: geteuid(), app: UUID()), revision: UUID(),
            projects: projects)
    }

    @Test func preservesLocalItemsAndOnlyRetiresItsOwnLinks() throws {
        try exercise { root, service in
            let local = GuestWorkspace.Project(id: UUID(), name: "Local")
            let foreign = GuestWorkspace.Project(id: UUID(), name: "Foreign")
            let project = GuestWorkspace.Project(id: UUID(), name: "Widget")
            let localFolder = root.appending(path: local.name)
            try FileManager.default.createDirectory(at: localFolder, withIntermediateDirectories: true)
            let file = localFolder.appending(path: "file")
            try Data("local".utf8).write(to: file)
            let other = root.appending(path: foreign.name)
            try FileManager.default.createSymbolicLink(atPath: other.path, withDestinationPath: foreign.target)
            let links = GuestWorkspaceLinks(
                home: service.home, preferences: service.preferences,
                visible: { [local.mountName, foreign.mountName, project.mountName] }, verify: { _ in true })
            let manifest = request([local, foreign, project])
            let result = try #require(links.reconcile(manifest))
            #expect(result.states == [local.id: .collision, foreign.id: .collision, project.id: .ready])
            #expect(links.reconcile(manifest) == result)
            let item = root.appending(path: project.name)
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: item.path) == project.target)
            _ = links.reconcile(request([]))
            #expect(try Data(contentsOf: file) == Data("local".utf8))
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: other.path) == foreign.target)
            #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() == ["Foreign", "Local"])
        }
    }

    @Test func replacesOnlyItsOwnLinkOnReconnectAndConfirmsCleanup() throws {
        try exercise { root, service in
            let old = GuestWorkspace.Project(id: UUID(), name: "Widget")
            var fresh = old
            fresh.connection = UUID()
            let links = GuestWorkspaceLinks(
                home: service.home, preferences: service.preferences,
                visible: { [old.mountName, fresh.mountName] }, verify: { _ in true })
            let item = root.appending(path: old.name)
            #expect(links.reconcile(request([old]))?.states[old.id] == .ready)
            var next = request([fresh])
            next.retired = [old]
            let receipt = try #require(links.reconcile(next))
            #expect(receipt.cleaned == [old.backing])
            #expect(receipt.states[fresh.id] == .ready)
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: item.path) == fresh.target)
            try FileManager.default.removeItem(at: item)
            try Data("local".utf8).write(to: item)
            var detached = request([])
            detached.retired = [fresh]
            #expect(links.reconcile(detached)?.cleaned == [fresh.backing])
            #expect(try Data(contentsOf: item) == Data("local".utf8))
            #expect(links.reconcile(next)?.states[fresh.id] == .collision)
        }
    }

    @Test func preservesAReplacedLinkAndDoesNotFollowAForeignRoot() throws {
        try exercise { root, service in
            let project = GuestWorkspace.Project(id: UUID(), name: "Widget")
            let links = GuestWorkspaceLinks(
                home: service.home, preferences: service.preferences, visible: { [project.mountName] },
                verify: { _ in true })
            let manifest = request([project])
            #expect(links.reconcile(manifest)?.states[project.id] == .ready)
            let item = root.appending(path: project.name)
            try FileManager.default.removeItem(at: item)
            try FileManager.default.createSymbolicLink(atPath: item.path, withDestinationPath: "/other")
            _ = links.reconcile(request([]))
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: item.path) == "/other")
            try FileManager.default.removeItem(at: root)
            try FileManager.default.createSymbolicLink(at: root, withDestinationURL: service.home)
            #expect(links.reconcile(manifest)?.states[project.id] == .blocked)
            #expect(try FileManager.default.contentsOfDirectory(atPath: service.home.path) == ["workspace"])
        }
    }

    @Test func ignoresStaleWorkspaceReadback() async throws {
        let project = GuestWorkspace.Project(id: UUID(), name: "Widget")
        let manifest = request([project])
        let report = GuestWorkspace.Report(
            boot: manifest.boot, session: manifest.session, revision: manifest.revision,
            root: "/Users/proof/workspace", states: [project.id: .ready])
        for current in [true, false] {
            let sockets = try makeSocketPair()
            defer { for socket in sockets { close(socket) } }
            let selected = GuestWorkspace.Request(
                boot: manifest.boot, session: manifest.session, revision: current ? manifest.revision : UUID(),
                projects: manifest.projects)
            async let host = GuestSocketIO.perform {
                GuestStatusWire.checkGuest(on: sockets[0], workspace: selected)
            }
            async let guest = GuestSocketIO.perform {
                defer { shutdown(sockets[1], SHUT_WR) }
                return GuestStatusWire.respondToHost(
                    on: sockets[1], deadline: .now + .seconds(1),
                    details: {
                        .init(
                            macOSVersion: "27.3", macOSBuild: nil, availableBytes: nil,
                            xcode: .detected, commandLineTools: .unavailable, homebrew: .unavailable)
                    },
                    workspace: report, shutdownSession: manifest.session)
            }
            let (contact, response) = await (host, guest)
            #expect(response?.workspace == selected)
            #expect(contact?.workspace == (current ? report : nil))
        }
    }

    private func makeSocketPair() throws -> [Int32] {
        var sockets: [Int32] = [-1, -1]
        let result = sockets.withUnsafeMutableBufferPointer {
            socketpair(AF_UNIX, SOCK_STREAM, 0, $0.baseAddress)
        }
        try #require(result == 0)
        return sockets
    }

    @Test func waitsForEnumerationBeforeLookingUpANewProject() throws {
        try exercise { root, service in
            let project = GuestWorkspace.Project(id: UUID(), name: "Widget")
            let manifest = request([project])
            let absent = GuestWorkspaceLinks(
                home: service.home, preferences: service.preferences, visible: { [] },
                verify: { _ in
                    Issue.record("Looked up an absent name")
                    return false
                })
            #expect(absent.reconcile(manifest)?.states[project.id] == .unavailable)
            let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
            #expect(names.isEmpty)
            let invalid = GuestWorkspace.Project(id: UUID(), name: "../Widget")
            #expect(service.reconcile(request([invalid])) == nil)
            #expect(service.reconcile(request([project, project])) == nil)
        }
    }
}
