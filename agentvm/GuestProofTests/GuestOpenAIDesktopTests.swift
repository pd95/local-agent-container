import Foundation
import Testing

@testable import AgentVM

struct GuestOpenAIDesktopTests {
    @Test func rejectedFirstWriteLeavesThePreviousDefaultAndAllowsEnableAgain() throws {
        try withLocation { location in
            var config = ConfigurationFixture(nextWrite: .reject)
            let route = route(for: UUID(), port: 49152)
            #expect(throws: WriteFailure.conflict) {
                try GuestOpenAIDesktop.perform(.enable(route), at: location, via: &config)
            }
            try #require(FileManager.default.fileExists(atPath: location.receipt.path))
            #expect(try GuestOpenAIDesktop.perform(.refresh(route), at: location, via: &config) == .unchanged)
            #expect(config.writeCount == 1)
            #expect(config.user["model"] as? String == "prior-model")
            #expect(config.user["model_provider"] as? String == "openai")
            #expect(!FileManager.default.fileExists(atPath: location.receipt.path))
            #expect(try GuestOpenAIDesktop.perform(.enable(route), at: location, via: &config) == .enabled)
            #expect(config.user["model"] as? String == "relay-model")
            #expect(config.user["web_search"] as? String == "disabled")
        }
    }

    @Test func firstWriteWithLostReplyCanRefreshAndRestoreThePreviousDefault() throws {
        try withLocation { location in
            var config = ConfigurationFixture(nextWrite: .loseReply)
            let registration = UUID()
            let first = route(for: registration, port: 49152)
            let reconnect = route(for: registration, port: 49153)
            #expect(throws: WriteFailure.lostReply) {
                try GuestOpenAIDesktop.perform(.enable(first), at: location, via: &config)
            }
            try #require(config.user["model"] as? String == "relay-model")
            #expect(try GuestOpenAIDesktop.perform(.refresh(reconnect), at: location, via: &config) == .unchanged)
            let provider = GuestOpenAIRoute.provider(for: registration)
            let providers = config.user["model_providers"] as? [String: [String: Any]]
            #expect(providers?[provider]?["base_url"] as? String == reconnect.baseURL)
            #expect(
                try GuestOpenAIDesktop.perform(.restore(replaceLaterEdits: false), at: location, via: &config)
                    == .restored)
            #expect(config.user["model"] as? String == "prior-model")
            #expect(config.user["model_provider"] as? String == "openai")
            #expect(config.user["web_search"] as? String == "cached")
            #expect(!FileManager.default.fileExists(atPath: location.receipt.path))
        }
    }

    @Test func aLegacyReceiptSnapshotsTheExistingSearchSettingWhenRefreshed() throws {
        try withLocation { location in
            var config = ConfigurationFixture(nextWrite: .succeed)
            let route = route(for: UUID(), port: 49152)
            #expect(try GuestOpenAIDesktop.perform(.enable(route), at: location, via: &config) == .enabled)
            // Reproduce a save from a build that did not manage this key.
            let data = try Data(contentsOf: location.receipt)
            var receipt = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            for key in ["before", "applied"] {
                var values = try #require(receipt[key] as? [String: String])
                values.removeValue(forKey: "web_search")
                receipt[key] = values
            }
            try JSONSerialization.data(withJSONObject: receipt).write(to: location.receipt)
            config.user["web_search"] = "live"
            #expect(try GuestOpenAIDesktop.perform(.refresh(route), at: location, via: &config) == .unchanged)
            #expect(config.user["web_search"] as? String == "disabled")
            #expect(
                try GuestOpenAIDesktop.perform(.restore(replaceLaterEdits: false), at: location, via: &config)
                    == .restored)
            #expect(config.user["web_search"] as? String == "live")
        }
    }

    @Test func ambiguousFirstWriteLeavesTheReceiptAndUserConfigUntouched() throws {
        try withLocation { location in
            var config = ConfigurationFixture(nextWrite: .reject)
            let route = route(for: UUID(), port: 49152)
            #expect(throws: WriteFailure.conflict) {
                try GuestOpenAIDesktop.perform(.enable(route), at: location, via: &config)
            }
            let receipt = try Data(contentsOf: location.receipt)
            config.user["model"] = "user-edit"
            #expect(throws: GuestDeveloperToolsError.self) {
                try GuestOpenAIDesktop.perform(.refresh(route), at: location, via: &config)
            }
            #expect(
                try GuestOpenAIDesktop.perform(.restore(replaceLaterEdits: false), at: location, via: &config)
                    == .restoreNeedsApproval)
            #expect(config.writeCount == 1)
            #expect(config.user["model"] as? String == "user-edit")
            #expect(config.user["model_provider"] as? String == "openai")
            #expect(try Data(contentsOf: location.receipt) == receipt)
        }
    }

    private struct ConfigurationFixture: GuestOpenAIDesktop.ConfigurationAccess {
        enum NextWrite { case reject, loseReply, succeed }

        var nextWrite: NextWrite
        var user: [String: Any] = ["model": "prior-model", "model_provider": "openai", "web_search": "cached"]
        var writeCount = 0
        private var revision = 0

        init(nextWrite: NextWrite) { self.nextWrite = nextWrite }

        func readConfiguration(_ file: URL) -> GuestOpenAIDesktop.Configuration {
            .init(effective: user, user: user, version: String(revision))
        }

        mutating func write(_ values: GuestOpenAIDesktop.Values, to file: URL, version: String) throws {
            writeCount += 1
            let result = nextWrite
            nextWrite = .succeed
            guard version == String(revision), result != .reject else { throw WriteFailure.conflict }
            for (key, fragment) in values {
                let value = try JSONSerialization.jsonObject(with: fragment, options: .fragmentsAllowed)
                let parts = key.split(separator: ".", maxSplits: 1).map(String.init)
                if parts.count == 1 {
                    user[key] = value is NSNull ? nil : value
                } else {
                    var table = user[parts[0]] as? [String: Any] ?? [:]
                    table[parts[1]] = value is NSNull ? nil : value
                    user[parts[0]] = table.isEmpty ? nil : table
                }
            }
            revision += 1
            if result == .loseReply { throw WriteFailure.lostReply }
        }
    }

    private enum WriteFailure: Error {
        case conflict, lostReply
    }

    private func route(for registration: UUID, port: Int) -> GuestOpenAIDesktop.Route {
        .init(
            registration: registration, baseURL: "http://127.0.0.1:\(port)/v1", catalog: Data("{}".utf8),
            model: "relay-model", authArguments: ["proof"])
    }

    private func withLocation(_ test: (GuestOpenAIDesktop.Location) throws -> Void) throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appending(path: UUID().uuidString)
        try files.createDirectory(
            at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: directory) }
        let location = GuestOpenAIDesktop.Location(
            config: directory.appending(path: "config.toml"), service: directory,
            helper: URL(filePath: "/test/AgentVM-Guest"))
        try test(location)
    }
}
