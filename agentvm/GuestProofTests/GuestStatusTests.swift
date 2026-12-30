import Darwin
import Foundation
import OpenDirectory
import Testing

@testable import AgentVM

struct GuestStatusTests {
    @Test func accessibilityGuidanceSeparatesAppTrustFromTargetSelection() {
        let older = OperatingSystemVersion(majorVersion: 26, minorVersion: 5, patchVersion: 0)
        let current = OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0)
        let guidance = GuestSessionSettings.accessibilityGuidance
        #expect(guidance(older, false).contains("~/Applications/AgentVM-Guest.app"))
        #expect(guidance(current, false).contains("Recently Requested"))
        #expect(!GuestSessionSettings.offersAppControlScopes(on: older))
        #expect(GuestSessionSettings.offersAppControlScopes(on: current))
        #expect(guidance(current, true).contains("ⓘ"))
        #expect(guidance(current, true).contains("remove AgentVM-Guest"))
        #expect(GuestSessionSettings.SettingsPane.accessibility.url?.query == "Privacy_Accessibility")
    }

    @Test func readsNativeSystemOffersWithoutAMarketingName() {
        let output = """
            Software Update Tool
            Finding available software
            Software Update found the following new or updated software:
            * Label: macOS 27.3.1-26C91
                Title: macOS 27.3.1, Version: 27.3.1, Size: 3023594KiB, Recommended: YES, Action: restart,
            """
        let named = """
            * Label: macOS Golden Gate 27.4-26D81
                Title: macOS Golden Gate 27.4, Version: 27.4, Recommended: YES, Action: restart
            """
        let parse = GuestSoftwareInventory.Check.softwareUpdateList
        let offer = VMGuestSystem(release: "27.3.1", build: "26C91")
        #expect(parse(Data(output.utf8)) == [offer])
        #expect(parse(Data((output + "\n" + named).utf8)) == [offer, .init(release: "27.4", build: "26D81")])
        let wrongTitle = output.replacingOccurrences(of: "Title: macOS 27", with: "Title: macOS Tahoe 27")
        #expect(parse(Data(wrongTitle.utf8)) == nil)
        #expect(parse(Data(output.replacingOccurrences(of: "-26C91", with: "").utf8)) == nil)
        #expect(parse(Data(output.replacingOccurrences(of: "restart,", with: "install,").utf8)) == nil)
        #expect(parse(Data((output + "\n* Label: macOS 27.4").utf8)) == nil)
        #expect(parse(Data("* Label: Command Line Tools-27.3".utf8)) == nil)
        #expect(parse(Data("Software Update Tool\nFinding available software\nNo new software available.".utf8)) == [])
    }

    @Test func readsOnlyCompleteGuestSystemOffers() {
        let output = """
            Software Update found the following new or updated software:
            * Label: macOS Tahoe 26.5-25F71
                Title: macOS Tahoe 26.5, Version: 26.5, Size: 7137522KiB, Recommended: YES, Action: restart
            """
        let parse = GuestSoftwareInventory.Check.softwareUpdateList
        #expect(parse(Data(output.utf8)) == [.init(release: "26.5", build: "25F71")])
        #expect(parse(Data("No new software available.".utf8)) == [])
        #expect(parse(Data((output + "\nNo new software available.").utf8)) == nil)
        #expect(parse(Data((output + ", Version: 26.6").utf8)) == nil)
        #expect(parse(Data("No connection".utf8)) == nil)
        #expect(parse(Data(output.replacingOccurrences(of: "25F71", with: "").utf8)) == nil)
        #expect(parse(Data(output.replacingOccurrences(of: "Version: 26.5", with: "Version: 26.6").utf8)) == nil)
        #expect(parse(Data(output.replacingOccurrences(of: "Action: restart", with: "Action: install").utf8)) == nil)
        #expect(parse(Data((output + "\n" + output).utf8)) == nil)
    }
    @Test(arguments: [false, true])
    func shutdownOnlyReachesTheSelectedGuestSession(changed: Bool) async throws {
        let sockets = try makeSocketPair()
        defer { for socket in sockets { close(socket) } }
        let session = GuestShutdown.Session(guestBoot: UUID(), user: 501, app: UUID())
        let request = GuestShutdown.Request(id: UUID(), hostBoot: UUID(), session: session)
        let current = changed ? GuestShutdown.Session(guestBoot: session.guestBoot, user: 501, app: UUID()) : session
        async let host = GuestSocketIO.perform { GuestStatusWire.checkGuest(on: sockets[0], shutdown: request) }
        async let guest = GuestSocketIO.perform {
            GuestStatusWire.respondToHost(
                on: sockets[1], deadline: .now + .seconds(1),
                details: {
                    .init(
                        macOSVersion: "27.3", macOSBuild: nil, availableBytes: nil, xcode: .unavailable,
                        commandLineTools: .unavailable, homebrew: .unavailable)
                },
                shutdownSession: current)
        }
        let (contact, response) = await (host, guest)
        #expect(contact != nil)
        #expect(response?.shutdown == (changed ? nil : request))
    }

    @Test func preservesGuestAuthorizationInputAcrossBothTransports() throws {
        let session = GuestExecWire.Session(
            version: GuestExecWire.version, guestBoot: UUID(), effectiveUser: 501, appSession: UUID())
        let expected = GuestXcodeMCP(
            session: session, developerDirectory: "/Applications/Xcode.app/Contents/Developer",
            version: "27.3", build: "27C47", permission: .ordinary, serverRunning: false)
        let change = GuestXcodeMCP.Change(id: UUID(), expected: expected, policy: .allAgents, administrator: "proof")
        let ordinary = GuestXcodeMCP.Change(id: UUID(), expected: expected, policy: .ordinary, administrator: "proof")
        let sockets = try makeSocketPair()
        defer { for socket in sockets { close(socket) } }
        for sample in ["  !'\"\\$  ", "e\u{301}éß🔑", String(repeating: "a", count: 256)] {
            let deadline = ContinuousClock.now + .seconds(1)
            try #require(GuestSocketIO.writeMessage(sample, on: sockets[0], deadline: deadline))
            let received = try #require(GuestSocketIO.readMessage(String.self, on: sockets[1], deadline: deadline))
            let data = try JSONEncoder().encode(GuestXcodeMCP.AuthorizationInput(change: change, password: received))
            let input = try JSONDecoder().decode(GuestXcodeMCP.AuthorizationInput.self, from: data)
            #expect(input.password.utf8.elementsEqual(sample.utf8))
            let pipe = Pipe()
            try input.sendPassword(to: pipe.fileHandleForWriting)
            let bytes = try pipe.fileHandleForReading.readToEnd()
            #expect(bytes == Data("\(sample)\n".utf8))
            #expect(!input.arguments.contains { $0.contains(sample) })
            #expect(input.arguments.prefix(7) == ["-k", "-S", "-p", "", "--", "/bin/sh", "-c"])
            #expect(input.arguments.suffix(2) == [expected.developerDirectory, "--unsafe-always-allow-all-agents"])
            let restore = GuestXcodeMCP.AuthorizationInput(change: ordinary, password: sample)
            #expect(restore.arguments == Array(input.arguments.dropLast()))
        }
    }

    @Test func distinguishesGuestSudoFromXcodeCommandFailures() {
        typealias Failure = GuestXcodeMCP.AuthorizationFailure
        #expect(Failure.fromSudo(1) == .sudoFailed)
        #expect(Failure.fromSudo(14) == .sudoFailed)
        #expect(Failure.fromSudo(40) == .selectionUnavailable)
        #expect(Failure.fromSudo(41) == .selectionChanged)
        #expect(Failure.fromSudo(42) == .commandFailed)
    }

    @Test func classifiesOnlyRecognizedGuestSudoMessages() {
        typealias Failure = GuestXcodeMCP.AuthorizationFailure
        func classify(_ output: String) -> Failure {
            var diagnostic = GuestXcodeMCP.SudoDiagnostic()
            for byte in output.utf8 { diagnostic.append([byte][...]) }
            return Failure.fromSudo(1, diagnostic: diagnostic)
        }
        let missing = "sudo: no password was provided\n"
        #expect(classify("Sorry, try again.\n" + missing) == .authenticationRejected)
        #expect(classify("sudo: 1 incorrect password attempt\n") == .authenticationRejected)
        #expect(classify(missing) == .missingPassword)
        #expect(classify("sudo: a password is required\n") == .missingPassword)
        #expect(classify("sudo: sorry, you must have a tty to run sudo\n") == .terminalRequired)
        #expect(classify("proof is not in the sudoers file.\n") == .policyDenied)
        #expect(classify("sudo: user proof is not allowed to execute something\n") == .policyDenied)
        #expect(classify("unrecognized synthetic output") == .sudoFailed)
        #expect(classify(missing + String(repeating: "x", count: 4096)) == .sudoFailed)
        var diagnostic = GuestXcodeMCP.SudoDiagnostic()
        diagnostic.append(Array(missing.utf8)[...])
        #expect(Failure.fromSudo(42, diagnostic: diagnostic) == .commandFailed)
    }

    @Test func distinguishesGuestAccountLookupFromPasswordRejection() {
        typealias Failure = GuestAdministratorValidation.VerificationFailure
        let invalid = Int(kODErrorCredentialsInvalid.rawValue)
        let rejected = NSError(domain: ODFrameworkErrorDomain, code: invalid)
        let missing = NSError(domain: ODFrameworkErrorDomain, code: Int(kODErrorRecordNoLongerExists.rawValue))
        let foreign = NSError(domain: NSPOSIXErrorDomain, code: invalid)
        #expect(Failure.classify(rejected, at: .node) == .nodeUnavailable)
        #expect(Failure.classify(rejected, at: .account) == .accountUnavailable)
        #expect(Failure.classify(rejected, at: .password) == .credentialsInvalid)
        #expect(Failure.classify(missing, at: .account) == .accountMissing)
        #expect(Failure.classify(missing, at: .password) == .accountMissing)
        #expect(Failure.classify(foreign, at: .password) == .verificationUnavailable)
        #expect(Failure.checkUser("501", expected: 501, console: 501) == nil)
        #expect(Failure.checkUser("502", expected: 501, console: 501) == .userMismatch)
        #expect(Failure.checkUser("501", expected: 501, console: nil) == .userMismatch)
        #expect(Failure.checkUser(nil, expected: 501, console: 501) == .accountUnavailable)
    }

    @Test(arguments: [false, true])
    func administratorStatusRequiresTheCurrentGuestSession(changed: Bool) async throws {
        let sockets = try makeSocketPair()
        defer { for socket in sockets { close(socket) } }
        let session = GuestShutdown.Session(guestBoot: UUID(), user: 501, app: UUID())
        let account = GuestAdministratorVerification.Account(session: session, username: "proof")
        let current = GuestShutdown.Session(
            guestBoot: session.guestBoot, user: 501, app: changed ? UUID() : session.app)
        let signedIn = GuestAdministratorVerification.Account(session: current, username: "proof")
        let status = GuestAdministratorVerification.Status(
            boot: UUID(), account: account, saved: true, generation: UUID(), result: .rejected)
        let evidence = GuestSetupPlan.RestartEvidence(
            guestBoot: session.guestBoot, consoleUser: 501, guestSystem: .init(release: "27.3", build: nil))
        async let host = GuestSocketIO.perform {
            GuestStatusWire.checkGuest(on: sockets[0], requestSystem: true, administrator: status)
        }
        async let guest = GuestSocketIO.perform {
            GuestStatusWire.respondToHost(
                on: sockets[1], deadline: .now + .seconds(1),
                details: {
                    .init(
                        macOSVersion: "27.3", macOSBuild: nil, availableBytes: nil, xcode: .unavailable,
                        commandLineTools: .unavailable, homebrew: .unavailable)
                },
                restartEvidence: evidence, administrator: signedIn)
        }
        let (contact, response) = await (host, guest)
        #expect(contact?.administrator == signedIn)
        #expect(response?.checkedAdministrator == true)
        #expect(response?.administrator == (changed ? nil : status))
    }

    @Test func systemSampleCarriesOnlyTheCurrentGuestSession() async throws {
        let session = GuestExecWire.Session(
            version: GuestExecWire.version, guestBoot: UUID(), effectiveUser: 501, appSession: UUID())
        let sample = GuestXcodeMCP(
            session: session, developerDirectory: "/Applications/Xcode.app/Contents/Developer",
            version: "27.3", build: "27C47", permission: .ordinary, serverRunning: false)
        let system = VMGuestSystem(release: "27.3", build: "26C62")
        let evidence = GuestSetupPlan.RestartEvidence(
            guestBoot: session.guestBoot, consoleUser: session.effectiveUser, guestSystem: system)
        for active in [true, false] {
            let sockets = try makeSocketPair()
            defer { for socket in sockets { close(socket) } }
            async let host = GuestSocketIO.perform { GuestStatusWire.checkGuest(on: sockets[0], requestSystem: true) }
            async let guest = GuestSocketIO.perform {
                GuestStatusWire.respondToHost(
                    on: sockets[1], deadline: .now + .seconds(1),
                    details: {
                        .init(
                            macOSVersion: "27.3", macOSBuild: nil, availableBytes: nil,
                            xcode: .detected, commandLineTools: .unavailable, homebrew: .unavailable)
                    },
                    restartEvidence: evidence, execSession: active ? session : nil,
                    xcodeMCP: sample)
            }
            let (contact, _) = await (host, guest)
            #expect(contact?.guestSystem == system)
            #expect(abs(try #require(contact?.clockOffset)) < 1)
            #expect(contact?.xcodeMCP == (active ? sample : nil))
        }
    }

    @Test func guestBuildEvidenceExpiresIndependentlyOfHeartbeats() {
        let session = GuestShutdown.Session(guestBoot: UUID(), user: 501, app: UUID())
        let installed = GuestBuild(identity: Data(repeating: 1, count: 20))
        let offered = GuestBuild(identity: Data(repeating: 2, count: 20))
        let report = GuestBuild.Report(session: session, installed: installed, offered: offered)
        var boot = VMBoot(id: UUID(), networkConnected: false, shutdownSession: session, lastGuestContact: 100)
        boot.guestBuild = report
        boot.guestBuildObservedAt = 100
        #expect(boot.liveGuestBuild(at: 101) == report)
        #expect(boot.liveGuestBuild(at: 106) == nil)
        boot.lastGuestContact = 121
        #expect(boot.liveGuestBuild(at: 121) == nil)
        boot.guestBuildObservedAt = 121
        boot.shutdownSession = .init(guestBoot: session.guestBoot, user: session.user, app: UUID())
        #expect(boot.liveGuestBuild(at: 121) == nil)
    }

    @Test func guestUpdateRequiresTheApprovedSourceAndAReconnectedTarget() {
        let session = GuestShutdown.Session(guestBoot: UUID(), user: 501, app: UUID())
        let installed = GuestBuild(identity: Data(repeating: 1, count: 20))
        let offered = GuestBuild(identity: Data(repeating: 2, count: 20))
        let request = GuestUpdate.Request(
            id: UUID(), hostBoot: UUID(), session: session, installed: installed.identity, offered: offered.identity)
        var report = GuestBuild.Report(session: session, installed: installed, offered: offered)
        #expect(!request.matches(report))
        report.supportsUpdate = true
        #expect(request.matches(report))
        #expect(!request.confirms(report))
        let claim = GuestUpdate.Claim(
            id: request.id, guestBoot: session.guestBoot, user: session.user, installed: installed.identity,
            offered: offered.identity)
        #expect(claim.matches(request))
        let stale = GuestUpdate.Claim(
            id: UUID(), guestBoot: session.guestBoot, user: session.user, installed: installed.identity,
            offered: offered.identity)
        #expect(!stale.matches(request))
        let newSession = GuestShutdown.Session(guestBoot: session.guestBoot, user: session.user, app: UUID())
        let replacement = GuestBuild.Report(session: newSession, installed: offered, offered: offered)
        #expect(request.confirms(replacement))
        #expect(!request.matches(replacement))
        #expect(!request.confirms(.init(session: session, installed: offered, offered: offered)))
        #expect(!request.confirms(.init(session: newSession, installed: installed, offered: offered)))
        let other = GuestShutdown.Session(guestBoot: session.guestBoot, user: 502, app: UUID())
        #expect(!request.confirms(.init(session: other, installed: offered, offered: offered)))
    }

    @Test func updateNoticesYieldToDisconnectAndFreshEvidence() {
        let session = GuestShutdown.Session(guestBoot: UUID(), user: 501, app: UUID())
        let build = GuestBuild(identity: Data(repeating: 1, count: 20))
        var boot = VMBoot(id: UUID(), networkConnected: false, shutdownSession: session, lastGuestContact: 100)
        boot.guestBuild = .init(session: session, installed: build, offered: build)
        boot.guestBuildObservedAt = 100
        boot.guestUpdateFinishedAt = 100
        boot.guestUpdateSession = session
        boot.guestUpdate = .updated
        #expect(boot.guestGuidance(at: 101)?.contains("reconnected") == true)
        #expect(boot.guestGuidance(at: 106)?.contains("sign in") == true)
        boot.lastGuestContact = 131
        boot.guestBuildObservedAt = 131
        #expect(boot.guestGuidance(at: 131) == nil)
        boot.guestUpdate = .unconfirmed
        boot.guestUpdateFinishedAt = 131
        #expect(boot.guestGuidance(at: 132)?.contains("confirm") == true)
        let replacement = GuestShutdown.Session(guestBoot: session.guestBoot, user: session.user, app: UUID())
        boot.shutdownSession = replacement
        boot.guestBuild = .init(session: replacement, installed: build, offered: build)
        #expect(boot.guestGuidance(at: 132) == nil)
    }

    @Test func equivalentRebuildNeedsAnExplicitInstallerJobAndGuestSupport() throws {
        let session = GuestShutdown.Session(guestBoot: UUID(), user: 501, app: UUID())
        let fingerprint = String(repeating: "a", count: 64)
        let installed = GuestBuild(identity: Data(repeating: 1, count: 20), fingerprint: fingerprint)
        let offered = GuestBuild(identity: Data(repeating: 2, count: 20), fingerprint: fingerprint)
        var report = GuestBuild.Report(session: session, installed: installed, offered: offered, supportsUpdate: true)
        var boot = VMBoot(id: UUID(), networkConnected: true)
        #expect(boot.updateRequest(for: report) == nil)
        boot.pendingInstallerJob = UUID()
        #expect(boot.updateRequest(for: report) == nil)
        report.supportsInstallerUpdate = true
        let request = try #require(boot.updateRequest(for: report))
        #expect(request.installerJob == boot.pendingInstallerJob && request.matches(report))
        report.offered = nil
        #expect(!request.matches(report) && boot.updateRequest(for: report) == nil)
        report.offered = installed
        #expect(!request.matches(report) && boot.updateRequest(for: report) == nil)
        report.offered = GuestBuild(identity: offered.identity, fingerprint: String(repeating: "b", count: 64))
        boot.pendingInstallerJob = nil
        let changed = try #require(boot.updateRequest(for: report))
        #expect(changed.installerJob == nil && changed.matches(report))
    }

    @Test func startupWaitsForTheSetupMountButAllowsLegacyGuests() {
        var check = GuestStartupCheck()
        let session = GuestShutdown.Session(guestBoot: UUID(), user: 501, app: UUID())
        let installed = GuestBuild(identity: Data(repeating: 1, count: 20))
        var report = GuestBuild.Report(session: session, installed: installed, supportsUpdate: true)
        let first = check.isComplete(nil)
        let second = check.isComplete(report)
        #expect(!first && !second)
        report.offered = GuestBuild(identity: Data(repeating: 2, count: 20))
        let complete = check.isComplete(report)
        #expect(complete)
        var legacy = GuestStartupCheck()
        let attempts = (0..<4).map { _ in legacy.isComplete(nil) }
        #expect(attempts == [false, false, false, true])
    }

    @Test func manualRecoveryClearsTheStartupFailureWithoutRestoringCommandAccess() {
        var boot = VMBoot(id: UUID(), networkConnected: false, guestCommandReadiness: .revoked)
        boot.recordGuestUpdate(.unconfirmed, at: 100)
        boot.startupUpdateFailure = "Unconfirmed"
        boot.recordGuestUpdate(.launching, at: 101)
        #expect(boot.startupUpdateFailure == nil)
        #expect(boot.guestGuidance(at: 101)?.contains("Updating") == true)
        boot.recordGuestUpdate(.updated, at: 102)
        #expect(boot.startupUpdateFailure == nil)
        #expect(boot.guestCommandReadiness == .revoked)
    }

    @Test(arguments: [true, false])
    func guestBuildReportsRequireTheCurrentSession(matching: Bool) async throws {
        let sockets = try makeSocketPair()
        defer { for socket in sockets { close(socket) } }
        let session = GuestShutdown.Session(guestBoot: UUID(), user: 501, app: UUID())
        let other = GuestShutdown.Session(guestBoot: session.guestBoot, user: session.user, app: UUID())
        let report = GuestBuild.Report(
            session: matching ? session : other, installed: .init(identity: Data(repeating: 1, count: 20)),
            offered: .init(identity: Data(repeating: 2, count: 20)))
        let evidence = GuestSetupPlan.RestartEvidence(
            guestBoot: session.guestBoot, consoleUser: session.user, guestSystem: .init(release: "27.3", build: nil))
        async let host = GuestSocketIO.perform { GuestStatusWire.checkGuest(on: sockets[0], requestSystem: true) }
        async let guest = GuestSocketIO.perform {
            GuestStatusWire.respondToHost(
                on: sockets[1], deadline: .now + .seconds(1),
                details: {
                    .init(
                        macOSVersion: "27.3", macOSBuild: nil, availableBytes: nil, xcode: .unavailable,
                        commandLineTools: .unavailable, homebrew: .unavailable)
                },
                restartEvidence: evidence, shutdownSession: session,
                sessionSettings: .init(automaticLogin: .thisUser, idleLockPassword: .never),
                guestBuild: { report })
        }
        let (contact, _) = await (host, guest)
        #expect(contact?.guestBuild == (matching ? report : nil))
        #expect(contact?.sessionSettings?.unattendedReadiness == (matching ? true : nil))
        #expect(contact?.exec == nil)
    }

    @Test func derivesUniqueBoundedBonjourNamesAndPreservesTheDisplayName() {
        let vm = UUID()
        let name = "Build & Test 1"
        let first = GuestComputerName(vm: vm, name: name)
        let other = GuestComputerName(vm: UUID(), name: "Build + Test 1")
        #expect(first.computer == name && first.local.hasPrefix("build-test-1-"))
        #expect(first.local != other.local && first.isValid && other.isValid)
        let fallback = GuestComputerName(vm: vm, name: "✦")
        #expect(fallback.local.hasPrefix("vm-") && fallback.isValid)
        let long = GuestComputerName(vm: vm, name: String(repeating: "a", count: 80))
        #expect(long.local.utf8.count == 63 && long.isValid)
        #expect(!GuestComputerName(vm: vm, name: "a\nb").isValid)
        #expect(!GuestComputerName.validLocal("-unsafe"))
        #expect(!GuestComputerName.validLocal("other.local"))
    }

    @Test func cloneLockReviewRequiresTheExactAccountAndSurvivesMatchingNames() {
        let vm = UUID()
        let login = GuestSessionSettings.Login(user: 501, accountID: UUID())
        var target = GuestComputerName(vm: vm, name: "Proof")
        target.lockReview = .init(vm: vm, login: login)
        let reading = GuestComputerName.Reading(
            computer: target.computer, local: target.local, attempted: target, keptCurrent: target.lockReview)
        var settings = GuestSessionSettings(login: login, automaticLogin: .thisUser, idleLockPassword: .immediately)
        #expect(reading.needsRequest(target))
        let kept = reading.keepsCurrent(target.lockReview, settings: settings)
        #expect(kept)
        let differentVM = reading.keepsCurrent(.init(vm: UUID(), login: login), settings: settings)
        #expect(!differentVM)
        settings.automaticLogin = .off
        let disabledLogin = reading.keepsCurrent(target.lockReview, settings: settings)
        #expect(!disabledLogin)
        settings.automaticLogin = .thisUser
        settings.login = .init(user: login.user, accountID: UUID())
        let differentUser = reading.keepsCurrent(target.lockReview, settings: settings)
        #expect(!differentUser)
        settings.login = nil
        let unknown = reading.keepsCurrent(target.lockReview, settings: settings)
        #expect(!unknown)
        target.lockReview = nil
        #expect(!reading.needsRequest(target))
    }

    @Test(arguments: [true, false])
    func sendsComputerNameOnlyForAnInstalledGuestWithAMismatch(matching: Bool) async throws {
        let sockets = try makeSocketPair()
        defer { for socket in sockets { close(socket) } }
        let session = GuestShutdown.Session(guestBoot: UUID(), user: 501, app: UUID())
        let target = GuestComputerName(vm: UUID(), name: "Build & Test")
        let account = GuestAdministratorVerification.Account(session: session, username: "proof")
        let status = GuestAdministratorVerification.Status(
            boot: UUID(), account: account, saved: true, generation: UUID(), result: .rejected)
        let reading = GuestComputerName.Reading(
            computer: matching ? target.computer : "Old VM", local: matching ? target.local : "old-vm")
        let evidence = GuestSetupPlan.RestartEvidence(
            guestBoot: session.guestBoot, consoleUser: session.user, guestSystem: .init(release: "27.3", build: nil))
        async let host = GuestSocketIO.perform {
            GuestStatusWire.checkGuest(on: sockets[0], requestSystem: true, administrator: status, computerName: target)
        }
        async let guest = GuestSocketIO.perform {
            GuestStatusWire.respondToHost(
                on: sockets[1], deadline: .now + .seconds(1),
                details: {
                    .init(
                        macOSVersion: "27.3", macOSBuild: nil, availableBytes: nil, xcode: .unavailable,
                        commandLineTools: .unavailable, homebrew: .unavailable)
                },
                restartEvidence: evidence, shutdownSession: session, administrator: account, computerName: reading,
                guestBuild: { .init(session: session, installed: .init(identity: Data(repeating: 1, count: 20))) })
        }
        let (contact, reply) = await (host, guest)
        #expect(contact?.computerName == reading)
        #expect(reply?.administrator == status)
        #expect(reply?.computerName == (matching ? nil : target))
    }

    @Test func rejectsUnreliableClockSamples() {
        #expect(GuestStatusWire.clockOffset(guest: 500, start: 100, end: 101, elapsed: 1) == 399.5)
        #expect(GuestStatusWire.clockOffset(guest: nil, start: 100, end: 101, elapsed: 1) == nil)
        #expect(GuestStatusWire.clockOffset(guest: .infinity, start: 100, end: 101, elapsed: 1) == nil)
        #expect(GuestStatusWire.clockOffset(guest: 500, start: 100, end: 102, elapsed: 2) == nil)
        #expect(GuestStatusWire.clockOffset(guest: 500, start: 100, end: 101, elapsed: 0.1) == nil)
    }

    @Test func warnsOnlyForPersistentClockOffsetsOnTheSameGuestBoot() {
        var boot = VMBoot(id: UUID(), networkConnected: false)
        var contact = GuestStatusWire.Contact(details: nil, clockOffset: -600, checkedSystem: true)
        contact.shutdownSession = .init(guestBoot: UUID(), user: 501, app: UUID())
        func receive(_ uptime: TimeInterval) {
            boot.observeClock(contact, at: uptime)
            boot.lastGuestContact = uptime
        }
        receive(100)
        #expect(boot.clockHint(at: 100) == nil)
        boot.lastGuestContact = 114
        receive(115)
        #expect(boot.clockHint(at: 115)?.contains("10 minutes behind") == true)
        #expect(boot.clockHint(at: 121) == nil)
        boot.lastGuestContact = 136
        #expect(boot.clockHint(at: 136) == nil)
        receive(137)
        #expect(boot.clockHint(at: 137) == nil)
        contact.clockOffset = 600
        receive(138)
        #expect(boot.clockHint(at: 138) == nil)
        receive(139)
        #expect(boot.clockHint(at: 139)?.contains("10 minutes ahead") == true)
        contact.shutdownSession = .init(guestBoot: UUID(), user: 501, app: UUID())
        receive(140)
        #expect(boot.clockHint(at: 140) == nil)
        receive(141)
        contact.clockOffset = 299
        receive(142)
        #expect(boot.clockHint(at: 142) == nil)
        contact.clockOffset = -600
        receive(143)
        receive(150)
        #expect(boot.clockHint(at: 150) == nil)
        receive(151)
        contact.clockOffset = nil
        receive(152)
        #expect(boot.clockHint(at: 152) == nil)
    }

    @Test func reportsOnlyUnambiguousPermissionsAndExpiresStaleSamples() {
        let ordinary = "Permission: enabled"
        let broad = "Permission: enabled (--unsafe-always-allow-all-agents)"
        #expect(GuestXcodeMCP.parse(ordinary).permission == .ordinary)
        #expect(GuestXcodeMCP.parse(broad).permission == .allAgents)
        #expect(GuestXcodeMCP.parse("Permission: disabled").permission == .disabled)
        #expect(GuestXcodeMCP.parse(ordinary + "\n" + broad).permission == .unavailable)
        #expect(GuestXcodeMCP.parse("Permission: enabled (unknown)").permission == .unavailable)
        #expect(GuestXcodeMCP.parse("mcp-server: running").permission == .unavailable)
        let session = GuestExecWire.Session(
            version: GuestExecWire.version, guestBoot: UUID(), effectiveUser: 501, appSession: UUID())
        let sample = GuestXcodeMCP(
            session: session, developerDirectory: "/Applications/Xcode.app/Contents/Developer",
            version: "27.3", build: "27C47", permission: .ordinary, serverRunning: false)
        var boot = VMBoot(id: UUID(), networkConnected: false, lastGuestContact: 100)
        boot.xcodeMCP = sample
        boot.xcodeMCPObservedAt = 100
        #expect(boot.liveXcodeMCP(at: 101) == sample)
        #expect(boot.liveXcodeMCP(at: 106) == nil)
        boot.lastGuestContact = 121
        #expect(boot.liveXcodeMCP(at: 121) == nil)
    }

    @Test func rejectsStaleOrdinaryApprovalAndAChangedInstallation() {
        let session = GuestExecWire.Session(
            version: GuestExecWire.version, guestBoot: UUID(), effectiveUser: 501, appSession: UUID())
        let path = "/Applications/Xcode.app/Contents/Developer"
        let ordinary = GuestXcodeMCP(
            session: session, developerDirectory: path, version: "27.3", build: "27C47",
            permission: .ordinary, serverRunning: false)
        let request = GuestXcodeMCP.Change(id: UUID(), expected: ordinary, policy: .ordinary, administrator: "")
        let broad = GuestXcodeMCP(
            session: session, developerDirectory: path, version: "27.3", build: "27C47",
            permission: .allAgents, serverRunning: false)
        let changed = GuestXcodeMCP(
            session: session, developerDirectory: path, version: "27.3", build: "27C48",
            permission: .ordinary, serverRunning: false)
        #expect(request.accepts(ordinary))
        #expect(!request.accepts(broad))
        #expect(!request.accepts(changed))
    }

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
                restartEvidence: release.isEmpty ? nil : evidence)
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
                })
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
                on: sockets[1], deadline: .now + .seconds(1), details: { details },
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
        let session = GuestShutdown.Session(guestBoot: evidence.guestBoot, user: evidence.consoleUser, app: UUID())
        let action = GuestRefreshPlan.Action(
            id: UUID(), planID: plan.id, bootID: stale ? UUID() : bootID, kind: .finalize, guest: evidence,
            session: session)
        let details = GuestDetails(
            macOSVersion: "27.3.0", macOSBuild: nil, availableBytes: nil,
            xcode: .unavailable, commandLineTools: .unavailable, homebrew: .unavailable)
        async let host = GuestSocketIO.perform { GuestStatusWire.checkGuest(on: sockets[0], setupPlan: plan) }
        async let guest = GuestSocketIO.perform {
            GuestStatusWire.respondToHost(
                on: sockets[1], deadline: .now + .seconds(1), details: { details },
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
                on: sockets[1], deadline: .now + .seconds(1), details: { details },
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
                on: sockets[1], deadline: .now + .seconds(1), details: { details },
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
