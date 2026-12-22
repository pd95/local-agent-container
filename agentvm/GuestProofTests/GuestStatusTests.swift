import Darwin
import Foundation
import Testing

@testable import AgentVM

struct GuestStatusTests {
    @Test(arguments: ["15.7.2", "malformed", ""])
    func ordinaryHeartbeatCanReportTheSystemWithoutCollectingGuestDetails(release: String) async throws {
        let sockets = try makeSocketPair()
        defer { for socket in sockets { close(socket) } }
        let system = VMGuestSystem(release: release, build: "24G325")
        let evidence = GuestSetupPlan.RestartEvidence(guestBoot: UUID(), consoleUser: 501, guestSystem: system)
        async let host = GuestSocketIO.perform { GuestStatusWire.checkGuest(on: sockets[0], requestSystem: true) }
        async let guest = GuestSocketIO.perform {
            GuestStatusWire.respondToHost(
                on: sockets[1], deadline: .now + .seconds(1),
                details: {
                    Issue.record("System sampling must not collect the guest inventory.")
                    return .init(
                        macOSVersion: release, macOSBuild: nil, availableBytes: nil, xcode: .unavailable,
                        commandLineTools: .unavailable, homebrew: .unavailable)
                },
                developerTools: nil, restartEvidence: release.isEmpty ? nil : evidence)
        }
        let (contact, _) = await (host, guest)
        #expect(contact != nil)
        #expect(contact?.guestSystem == (release == "15.7.2" ? system : nil))
    }

    @Test func systemPollingYieldsToFirstFeatureFrameAndThrottlesAttempts() {
        var polling = GuestSystemPolling()
        let start = ContinuousClock.now
        let firstFeatureFrame = polling.requestsSample(at: start, available: true, hasFeatureFrame: true)
        let firstSample = polling.requestsSample(at: start + .seconds(1), available: true, hasFeatureFrame: true)
        let tooEarly = polling.requestsSample(at: start + .seconds(15), available: true, hasFeatureFrame: false)
        let unavailable = polling.requestsSample(at: start + .seconds(16), available: false, hasFeatureFrame: false)
        let secondSample = polling.requestsSample(at: start + .seconds(16), available: true, hasFeatureFrame: true)
        let results = [firstFeatureFrame, firstSample, tooEarly, unavailable, secondSample]
        #expect(results == [false, true, false, false, true])
    }

    @Test func expiresGuestStatusIndependentlyOfNetworking() {
        let boot = VMBoot(id: UUID(), networkConnected: false, lastGuestContact: 100)
        #expect(boot.guestIsConnected(at: 101))
        #expect(!boot.guestIsConnected(at: 106))
        #expect(!boot.guestIsConnected(at: 99))
        #expect(!VMBoot(id: UUID(), networkConnected: true).guestIsConnected(at: 101))
    }

    @Test func confirmsBothSidesOfTheExchange() async throws {
        let sockets = try makeSocketPair()
        defer { for socket in sockets { close(socket) } }
        async let host = GuestSocketIO.perform { GuestStatusWire.checkGuest(on: sockets[0]) }
        async let guest = GuestStatusWire.withSocketIO {
            GuestStatusWire.respond(on: sockets[1], deadline: .now + .seconds(1))
        }
        let results = await (host, guest)
        #expect(results.0 != nil)
        #expect(results.1)
    }

    @Test(arguments: [0, 1, 2])
    func advertisesOnlyFullHomeMigrationJobsOverTheGuestConnection(kind: Int) async throws {
        let sockets = try makeSocketPair()
        defer { for socket in sockets { close(socket) } }
        let job = GuestCodexMigration.Request(
            id: UUID(), replacement: UUID(), boot: UUID(), role: .import,
            format: kind == 0 ? nil : GuestCodexMigration.currentFormat, recoveryVersion: kind == 2 ? 1 : nil)
        async let host = GuestSocketIO.perform { GuestStatusWire.checkGuest(on: sockets[0], codexMigration: job) }
        async let guest = GuestSocketIO.perform {
            GuestStatusWire.respondToHost(
                on: sockets[1], deadline: .now + .seconds(1),
                details: {
                    .init(
                        macOSVersion: "27.3.0", macOSBuild: "26C62", availableBytes: 1,
                        xcode: .notDetected, commandLineTools: .notDetected, homebrew: .notDetected)
                },
                developerTools: nil)
        }
        let (connected, contact) = await (host, guest)
        #expect(connected != nil)
        #expect(contact?.codexMigration == (kind == 0 ? nil : job))
    }

    @Test func requestsGuestDetailsAfterTheHeartbeat() async throws {
        let sockets = try makeSocketPair()
        defer { for socket in sockets { close(socket) } }
        let report = GuestDetails(
            macOSVersion: "27.3.0", macOSBuild: "26C62", availableBytes: 12_345,
            xcode: .detected, commandLineTools: .notDetected, homebrew: .unavailable)
        async let host = GuestSocketIO.perform { GuestStatusWire.checkGuest(on: sockets[0], requestDetails: true) }
        async let guest = GuestStatusWire.withSocketIO {
            GuestStatusWire.respond(on: sockets[1], deadline: .now + .seconds(1)) { report }
        }
        let result = await (host, guest)
        #expect(result.0?.details == report)
        #expect(result.1)
    }

    @Test func acceptsAnOlderGuestWithoutDetails() async throws {
        let sockets = try makeSocketPair()
        defer { for socket in sockets { close(socket) } }
        async let host = GuestSocketIO.perform { GuestStatusWire.checkGuest(on: sockets[0], requestDetails: true) }
        async let guest = GuestStatusWire.withSocketIO {
            defer { _ = shutdown(sockets[1], SHUT_WR) }
            return GuestStatusWire.respond(on: sockets[1], deadline: .now + .seconds(1))
        }
        let result = await (host, guest)
        #expect(result.0 == GuestStatusWire.Contact(details: nil))
        #expect(result.1)
    }

    @Test func newGuestDoesNotCollectDetailsWithoutARequest() async throws {
        let sockets = try makeSocketPair()
        defer { for socket in sockets { close(socket) } }
        async let host = GuestSocketIO.perform {
            defer { _ = shutdown(sockets[0], SHUT_WR) }
            return GuestStatusWire.checkGuest(on: sockets[0])
        }
        async let guest = GuestStatusWire.withSocketIO {
            GuestStatusWire.respond(on: sockets[1], deadline: .now + .seconds(1)) {
                Issue.record("An ordinary heartbeat must not collect guest details.")
                return GuestDetails(
                    macOSVersion: "27.3.0", macOSBuild: nil, availableBytes: nil,
                    xcode: .unavailable, commandLineTools: .unavailable, homebrew: .unavailable)
            }
        }
        let result = await (host, guest)
        #expect(result.0 == GuestStatusWire.Contact(details: nil))
        #expect(result.1)
    }

    @Test func handsOffOnlyTheJobRequestedOnTheCurrentConnection() async throws {
        let sockets = try makeSocketPair()
        defer { for socket in sockets { close(socket) } }
        let requested = UUID()
        let otherReport = GuestDeveloperToolsReport(jobID: UUID(), phase: .complete)
        async let host = GuestSocketIO.perform {
            GuestStatusWire.checkGuest(on: sockets[0], developerToolsID: requested)
        }
        let unexpectedDetails: @Sendable () -> GuestDetails = {
            Issue.record("A Developer Tools request must not collect Guest Details.")
            return GuestDetails(
                macOSVersion: "27.3.0", macOSBuild: nil, availableBytes: nil,
                xcode: .unavailable, commandLineTools: .unavailable, homebrew: .unavailable)
        }
        async let guest = GuestSocketIO.perform {
            GuestStatusWire.respondToHost(
                on: sockets[1], deadline: .now + .seconds(1), details: unexpectedDetails, developerTools: otherReport)
        }
        let result = await (host, guest)
        #expect(result.0 == GuestStatusWire.Contact(details: nil))
        #expect(result.1?.developerToolsID == requested)
    }

    @Test(arguments: [false, true])
    func returnsTheMatchingDeveloperToolsReport(_ homebrew: Bool) async throws {
        let sockets = try makeSocketPair()
        defer { for socket in sockets { close(socket) } }
        let result = GuestDeveloperToolsReport.Result(
            tool: homebrew ? .homebrew : .commandLineTools, version: homebrew ? "7.0.17" : "27.3.0.0.1796019205")
        let report = GuestDeveloperToolsReport(jobID: UUID(), phase: .complete, results: [result])
        async let host = GuestSocketIO.perform {
            GuestStatusWire.checkGuest(on: sockets[0], developerToolsID: report.jobID, homebrewJob: homebrew)
        }
        let details = GuestDetails(
            macOSVersion: "27.3.0", macOSBuild: nil, availableBytes: nil,
            xcode: .unavailable, commandLineTools: .unavailable, homebrew: .unavailable)
        async let guest = GuestSocketIO.perform {
            GuestStatusWire.respondToHost(
                on: sockets[1], deadline: .now + .seconds(1), details: { details }, developerTools: report)
        }
        let exchange = await (host, guest)
        #expect(exchange.0?.developerTools == report)
        #expect(exchange.1?.developerToolsID == report.jobID)
    }

    @Test(arguments: [false, true])
    func preservesTheHeartbeatForAGuestWithoutTheInstallerRequest(_ homebrew: Bool) async throws {
        let sockets = try makeSocketPair()
        defer { for socket in sockets { close(socket) } }
        async let host = GuestSocketIO.perform {
            GuestStatusWire.checkGuest(on: sockets[0], developerToolsID: UUID(), homebrewJob: homebrew)
        }
        async let legacyGuest = GuestStatusWire.withSocketIO {
            defer { _ = shutdown(sockets[1], SHUT_RDWR) }
            let deadline = ContinuousClock.now + .seconds(1)
            guard GuestStatusWire.respond(on: sockets[1], deadline: deadline),
                let request = GuestSocketIO.read(count: 20, on: sockets[1], deadline: deadline)
            else { return false }
            return request[3] == (homebrew ? 13 : 8)
        }
        let result = await (host, legacyGuest)
        #expect(result.0 == GuestStatusWire.Contact(details: nil))
        #expect(result.1)
    }

    @Test func sendsTheHomebrewSetupStepToTheCurrentGuest() async throws {
        let sockets = try makeSocketPair()
        defer { for socket in sockets { close(socket) } }
        let plan = GuestSetupPlan(id: UUID(), bootID: UUID(), steps: [.init(id: .homebrew, status: .waitingForGuest)])
        let details = GuestDetails(
            macOSVersion: "27.3.0", macOSBuild: nil, availableBytes: nil,
            xcode: .unavailable, commandLineTools: .unavailable, homebrew: .unavailable)
        async let host = GuestSocketIO.perform { GuestStatusWire.checkGuest(on: sockets[0], setupPlan: plan) }
        async let guest = GuestSocketIO.perform {
            GuestStatusWire.respondToHost(
                on: sockets[1], deadline: .now + .seconds(1), details: { details }, developerTools: nil)
        }
        let (contact, received) = await (host, guest)
        #expect(contact != nil)
        #expect(received?.setupPlan == plan)
    }

    @Test(arguments: [false, true])
    func carriesCodexReportsForBothInstallerSources(_ localArchive: Bool) async throws {
        let sockets = try makeSocketPair()
        defer { for socket in sockets { close(socket) } }
        let job = UUID()
        let report = GuestDeveloperToolsReport(
            jobID: job, phase: .complete, results: [.init(tool: .codex, version: "0.172.0")])
        let details = GuestDetails(
            macOSVersion: "27.3.0", macOSBuild: nil, availableBytes: nil,
            xcode: .unavailable, commandLineTools: .unavailable, homebrew: .unavailable)
        async let host = GuestSocketIO.perform {
            GuestStatusWire.checkGuest(
                on: sockets[0], developerToolsID: job, onlineJob: !localArchive, codexArchiveJob: localArchive)
        }
        async let guest = GuestSocketIO.perform {
            GuestStatusWire.respondToHost(
                on: sockets[1], deadline: .now + .seconds(1), details: { details }, developerTools: report)
        }
        let (contact, received) = await (host, guest)
        #expect(contact?.developerTools == report)
        #expect(received?.developerToolsID == job)
    }

    @Test(arguments: [false, true])
    func setupAcknowledgementRequiresTheCurrentBoot(_ stale: Bool) async throws {
        let sockets = try makeSocketPair()
        defer { for socket in sockets { close(socket) } }
        let bootID = UUID()
        let plan = GuestSetupPlan(
            id: UUID(), bootID: bootID, steps: [.init(id: .additionalFiles, status: .pending)],
            additionalFilesMounted: true)
        let action = GuestSetupPlan.Action(
            planID: plan.id, bootID: stale ? UUID() : bootID, kind: .additionalFilesDone)
        let details = GuestDetails(
            macOSVersion: "27.3.0", macOSBuild: nil, availableBytes: nil,
            xcode: .unavailable, commandLineTools: .unavailable, homebrew: .unavailable)
        async let host = GuestSocketIO.perform { GuestStatusWire.checkGuest(on: sockets[0], setupPlan: plan) }
        async let guest = GuestSocketIO.perform {
            GuestStatusWire.respondToHost(
                on: sockets[1], deadline: .now + .seconds(1), details: { details }, developerTools: nil,
                setupAction: action)
        }
        let result = await (host, guest)
        #expect(result.0?.setupAction == (stale ? nil : action))
        #expect(result.1?.setupPlan == plan)
    }

    @Test(arguments: [false, true])
    func aLegacyGuestCanIgnoreTheSetupPlan(_ refresh: Bool) async throws {
        let sockets = try makeSocketPair()
        defer { for socket in sockets { close(socket) } }
        let plan = GuestSetupPlan(
            id: UUID(), bootID: UUID(), steps: refresh ? [] : [.init(id: .guest, status: .pending)],
            refresh: refresh ? .init(restart: .init()) : nil)
        async let host = GuestSocketIO.perform { GuestStatusWire.checkGuest(on: sockets[0], setupPlan: plan) }
        async let guest = GuestStatusWire.withSocketIO {
            defer { _ = shutdown(sockets[1], SHUT_RDWR) }
            return GuestStatusWire.respond(on: sockets[1], deadline: .now + .seconds(1))
        }
        let result = await (host, guest)
        #expect(result.0 == GuestStatusWire.Contact(details: nil))
        #expect(result.1)
    }

    @Test(arguments: [false, true])
    func refreshRequestCarriesFreshEvidenceAndIgnoresAnActionFromAnotherBoot(_ stale: Bool) async throws {
        let sockets = try makeSocketPair()
        defer { for socket in sockets { close(socket) } }
        let bootID = UUID()
        let evidence = GuestSetupPlan.RestartEvidence(guestBoot: UUID(), consoleUser: 501)
        let evidenceWithSessionSettings = GuestSetupPlan.RestartEvidence(
            guestBoot: evidence.guestBoot, consoleUser: evidence.consoleUser, unattendedSettingsReady: true)
        let plan = GuestSetupPlan(
            id: UUID(), bootID: bootID, steps: [], refresh: .init(restart: .init(verified: true)))
        let action = GuestRefreshPlan.Action(
            id: UUID(), planID: plan.id, bootID: stale ? UUID() : bootID, kind: .finalize, guest: evidence)
        let details = GuestDetails(
            macOSVersion: "27.3.0", macOSBuild: nil, availableBytes: nil,
            xcode: .unavailable, commandLineTools: .unavailable, homebrew: .unavailable)
        async let host = GuestSocketIO.perform { GuestStatusWire.checkGuest(on: sockets[0], setupPlan: plan) }
        async let guest = GuestSocketIO.perform {
            GuestStatusWire.respondToHost(
                on: sockets[1], deadline: .now + .seconds(1), details: { details }, developerTools: nil,
                restartEvidence: evidenceWithSessionSettings, refreshAction: action)
        }
        let result = await (host, guest)
        #expect(result.0?.restartEvidence == evidence)
        #expect(result.0?.setupAction == nil)
        #expect(result.0?.refreshAction == (stale ? nil : action))
        #expect(result.1?.setupPlan == plan)
    }

    @Test(arguments: [false, true])
    func setupRestartEvidenceCanTravelWithOrWithoutAnAction(_ withAction: Bool) async throws {
        let sockets = try makeSocketPair()
        defer { for socket in sockets { close(socket) } }
        let bootID = UUID()
        let plan = GuestSetupPlan(id: UUID(), bootID: bootID, steps: [], restart: .init())
        let evidence = GuestSetupPlan.RestartEvidence(guestBoot: UUID(), consoleUser: 501)
        let action =
            withAction ? GuestSetupPlan.Action(planID: plan.id, bootID: bootID, kind: .additionalFilesDone) : nil
        let details = GuestDetails(
            macOSVersion: "27.3.0", macOSBuild: nil, availableBytes: nil,
            xcode: .unavailable, commandLineTools: .unavailable, homebrew: .unavailable)
        async let host = GuestSocketIO.perform { GuestStatusWire.checkGuest(on: sockets[0], setupPlan: plan) }
        async let guest = GuestSocketIO.perform {
            GuestStatusWire.respondToHost(
                on: sockets[1], deadline: .now + .seconds(1), details: { details }, developerTools: nil,
                setupAction: action, restartEvidence: evidence)
        }
        let result = await (host, guest)
        #expect(result.0?.restartEvidence == evidence)
        #expect(result.0?.setupAction == action)
        #expect(result.0?.supportsUnattendedUse == true)
        #expect(result.1?.setupPlan == plan)
    }

    @Test(arguments: [false, true])
    func sendsTheUnattendedSettingsChoiceOnlyForTheActivePlan(_ matchingPlan: Bool) async throws {
        let sockets = try makeSocketPair()
        defer { for socket in sockets { close(socket) } }
        let bootID = UUID()
        let plan = GuestSetupPlan(id: UUID(), bootID: bootID, steps: [], restart: .init(), unattendedUse: .pending)
        let evidence = GuestSetupPlan.RestartEvidence(
            guestBoot: UUID(), consoleUser: 501, unattendedSettingsReady: false)
        let action = GuestSetupPlan.Action(
            planID: matchingPlan ? plan.id : UUID(), bootID: bootID, kind: .keepCurrentUnattendedSettings)
        let details = GuestDetails(
            macOSVersion: "27.3.0", macOSBuild: nil, availableBytes: nil,
            xcode: .unavailable, commandLineTools: .unavailable, homebrew: .unavailable)
        async let host = GuestSocketIO.perform { GuestStatusWire.checkGuest(on: sockets[0], setupPlan: plan) }
        async let guest = GuestSocketIO.perform {
            GuestStatusWire.respondToHost(
                on: sockets[1], deadline: .now + .seconds(1), details: { details }, developerTools: nil,
                setupAction: action, restartEvidence: evidence)
        }
        let result = await (host, guest)
        #expect(result.0?.setupAction == (matchingPlan ? action : nil))
        #expect(result.0?.restartEvidence?.unattendedSettingsReady == false)
        #expect(result.1?.setupPlan == plan)
    }

    enum InvalidDetails: CaseIterable {
        case oversized, wrongNonce, invalidJSON, invalidFields
    }

    @Test(arguments: InvalidDetails.allCases)
    func ignoresInvalidDetailsWithoutLosingTheHeartbeat(_ invalid: InvalidDetails) async throws {
        let sockets = try makeSocketPair()
        defer { for socket in sockets { close(socket) } }
        async let host = GuestSocketIO.perform { GuestStatusWire.checkGuest(on: sockets[0], requestDetails: true) }
        async let guest = GuestStatusWire.withSocketIO {
            let deadline = ContinuousClock.now + .seconds(1)
            guard GuestStatusWire.respond(on: sockets[1], deadline: deadline),
                var header = GuestSocketIO.read(count: 20, on: sockets[1], deadline: deadline)
            else { return false }
            header[3] = 5
            let tail: [UInt8]
            switch invalid {
            case .oversized:
                tail = [4, 1]
            case .wrongNonce:
                header[4] ^= 1
                tail = [0, 1, 0]
            case .invalidJSON:
                tail = [0, 1, 0]
            case .invalidFields:
                let invalidReport = GuestDetails(
                    macOSVersion: "27.3\n", macOSBuild: nil, availableBytes: -1,
                    xcode: .unavailable, commandLineTools: .unavailable, homebrew: .unavailable)
                guard let body = try? JSONEncoder().encode(invalidReport) else { return false }
                tail = [0, UInt8(body.count)] + Array(body)
            }
            return GuestSocketIO.write(header + tail, on: sockets[1], deadline: deadline)
        }
        let result = await (host, guest)
        #expect(result.0 == GuestStatusWire.Contact(details: nil))
        #expect(result.1)
    }

    @Test func rejectsAnUnknownProtocolVersion() throws {
        let sockets = try makeSocketPair()
        defer { for socket in sockets { close(socket) } }
        let bytes = [UInt8(0x41), 0x56, 2, 1] + Array(repeating: 0, count: 16)
        let sent = bytes.withUnsafeBufferPointer { Darwin.send(sockets[0], $0.baseAddress, $0.count, 0) }
        try #require(sent == bytes.count)
        #expect(!GuestStatusWire.respond(on: sockets[1], deadline: .now + .seconds(1)))
    }

    @Test func boundsSilentAndTruncatedConnections() throws {
        let sockets = try makeSocketPair()
        defer { for socket in sockets { close(socket) } }
        let started = ContinuousClock.now
        #expect(!GuestStatusWire.respond(on: sockets[1], deadline: started + .milliseconds(75)))
        #expect(started.duration(to: .now) < .seconds(1))
        var byte = UInt8(0x41)
        try #require(Darwin.send(sockets[0], &byte, 1, 0) == 1)
        try #require(shutdown(sockets[0], SHUT_WR) == 0)
        #expect(!GuestStatusWire.respond(on: sockets[1], deadline: .now + .seconds(1)))
    }

    private func makeSocketPair() throws -> [Int32] {
        var sockets: [Int32] = [-1, -1]
        let result = sockets.withUnsafeMutableBufferPointer {
            socketpair(AF_UNIX, SOCK_STREAM, 0, $0.baseAddress)
        }
        try #require(result == 0)
        return sockets
    }
}
