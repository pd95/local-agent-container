import Darwin
import Foundation
import Testing
import UserNotifications
import Virtualization

@testable import AgentVM

@MainActor
struct VMDeveloperToolsRunTests {
    @Test func scopesAlertsToTheirOriginalLibraryAndCurrentRequest() throws {
        try withRuntime { vm in
            try withRuntime { other in
                let duplicate = VMRuntime(library: other.library, record: vm.record)
                try FileManager.default.createDirectory(at: duplicate.directory, withIntermediateDirectories: false)
                var boot = VMBoot(id: UUID(), networkConnected: false)
                boot.lastGuestContact = ProcessInfo.processInfo.systemUptime
                boot.installer = .init(request: UUID(), item: "proof", phase: .attention)
                let id = try #require(boot.attention(for: vm.record.id).first?.id)
                let alert = VMAttentionAlert(id: id, library: vm.library)
                let sibling = VMAttentionAlert(id: id, library: other.library)
                #expect(alert.identifier != sibling.identifier)
                let content = UNMutableNotificationContent()
                content.categoryIdentifier = VMAttentionAlert.category
                content.userInfo = alert.userInfo
                let request = UNNotificationRequest(identifier: alert.identifier, content: content, trigger: nil)
                let origin = try #require(VMAttentionAlert(.init(request), fallback: other.library))
                #expect(origin.library.root.path == vm.library.root.path)
                content.userInfo = sibling.userInfo
                let changed = UNNotificationRequest(identifier: alert.identifier, content: content, trigger: nil)
                #expect(VMAttentionAlert(.init(changed), fallback: other.library) == nil)
                let missingLibrary = VMLibrary(root: vm.directory.appending(path: "missing"))
                let missing = VMAttentionAlert(id: id, library: missingLibrary)
                guard case .unknown = missing.state() else {
                    Issue.record("Missing library was treated as stale")
                    return
                }
                try vm.library.write(vm.record, to: vm.directory.appending(path: "vm.json"))
                try other.library.write(vm.record, to: duplicate.directory.appending(path: "vm.json"))
                let runner = try VMFileLock(at: vm.lock)
                let otherRunner = try VMFileLock(at: duplicate.lock)
                var sessions: [VMFileLock] = []
                for runtime in [vm, duplicate] {
                    let directory = runtime.session(boot.id)
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                    sessions.append(try VMFileLock(at: directory.appending(path: "session.lock")))
                    try runtime.library.write(boot, to: runtime.statusFile)
                    try VMFileLock(at: runtime.stateLock).release()
                }
                defer {
                    for lock in sessions { lock.release() }
                    runner.release()
                    otherRunner.release()
                }
                guard case .active = origin.state(opening: true) else {
                    Issue.record("Live alert missing")
                    return
                }
                #expect(FileManager.default.fileExists(atPath: vm.attentionFile(id).path))
                #expect(!FileManager.default.fileExists(atPath: duplicate.attentionFile(id).path))
                let lock = try VMFileLock(at: vm.stateLock)
                guard case .unknown = origin.state() else {
                    Issue.record("Busy state was treated as stale")
                    return
                }
                lock.release()
                boot.installer?.phase = .verifying
                try vm.library.write(boot, to: vm.statusFile)
                guard case .stale = origin.state(), case .active = sibling.state() else {
                    Issue.record("Completed workflow affected the other library")
                    return
                }
                runner.release()
                guard case .stale = origin.state() else {
                    Issue.record("Stopped VM left a live alert")
                    return
                }
                try FileManager.default.removeItem(at: vm.directory)
                guard case .stale = origin.state(), case .active = sibling.state() else {
                    Issue.record("Retirement affected the other library")
                    return
                }
            }
        }
    }

    @Test func limitsProofNotificationsToExplicitDeliveryChecks() {
        #if DEBUG
            #expect(!VMAttentionNotifications.allowsAlerts(["AGENTVM_PROOF_RUNNER": "1"]))
            #expect(!VMAttentionNotifications.allowsAlerts(["AGENTVM_ASSISTED_PROOF": "console-free"]))
            #expect(
                VMAttentionNotifications.allowsAlerts([
                    "AGENTVM_PROOF_RUNNER": "1", "AGENTVM_PROOF_NOTIFICATIONS": "1",
                ]))
        #endif
        #expect(VMAttentionNotifications.allowsAlerts([:]))
    }

    @Test func toolRowsIgnoreStaleProbesAndTrackTheCurrentSession() throws {
        let session = GuestShutdown.Session(guestBoot: UUID(), user: 501, app: UUID())
        let replacement = GuestShutdown.Session(guestBoot: session.guestBoot, user: 501, app: UUID())
        var observations = GuestToolObservations()
        observations.updateSession(session)
        for tool in GuestDeveloperTool.installationOrder {
            let oldRequest = observations.begin(tool, session: session)
            let newRequest = observations.begin(tool, session: session)
            let old = try #require(oldRequest)
            let latest = try #require(newRequest)
            let installed = GuestToolInstallation.installed(version: "1.2.3", build: nil, supported: true)
            observations.finish(tool, request: latest, status: installed)
            observations.finish(tool, request: old, status: .notDetected)
            #expect(observations.status(for: tool, session: session) == installed)
        }
        let priorRequest = observations.begin(.xcode, session: session)
        let prior = try #require(priorRequest)
        observations.updateSession(replacement)
        let newRequest = observations.begin(.codex, session: replacement)
        let fresh = try #require(newRequest)
        let stale = observations.begin(.codex, session: session)
        #expect(stale == nil)
        observations.finish(.xcode, request: prior, status: .notDetected)
        #expect(observations.status(for: .xcode, session: replacement) == nil)
        observations.finish(.codex, request: fresh, status: .notDetected)
        #expect(observations.status(for: .codex, session: replacement) == .notDetected)
        #expect(observations.status(for: .codex, session: nil) == nil)
        observations.updateSession(nil)
        let localRequest = observations.begin(.xcode, session: nil)
        let local = try #require(localRequest)
        observations.updateSession(nil)
        let disconnected = observations.begin(.xcode, session: replacement)
        #expect(disconnected == nil)
        observations.finish(.xcode, request: local, status: .notDetected)
        #expect(observations.status(for: .xcode, session: nil) == .notDetected)
    }

    @Test func startupGuidanceWaitsOnlyForTheFirstContact() {
        var boot = VMBoot(id: UUID(), networkConnected: false)
        boot.waitingForFirstGuestUntil = 145
        #expect(boot.guestGuidance(at: 100) == "Waiting for AgentVM-Guest to connect…")
        #expect(!boot.guestIsConnected(at: 100))
        #expect(boot.guestGuidance(at: 146)?.contains("Open Console") == true)
        boot.startupWarning = "Failed to prepare the installer"
        #expect(boot.guestGuidance(at: 101)?.contains("Open Console") == true)
        boot.startupWarning = nil
        boot.waitingForFirstGuestUntil = nil
        boot.lastGuestContact = 101
        boot.waitingForFirstBuildUntil = 106
        #expect(boot.guestGuidance(at: 102) == "Waiting for AgentVM-Guest version information…")
        #expect(boot.guestGuidance(at: 107)?.contains("Open Console") == true)
        #expect(boot.guestGuidance(at: 108)?.contains("Open Console") == true)
        #expect(!boot.guestIsConnected(at: 108))
    }

    @Test func shutdownRetryIgnoresOnlyThePreviousFailure() {
        var boot = VMBoot(id: UUID(), networkConnected: false)
        let previous = UUID()
        boot.shutdownID = previous
        boot.shutdownFailure = "Stopped waiting"
        #expect(boot.shutdownFailure(ignoringAttempt: previous) == nil)
        #expect(boot.shutdownFailure(ignoringAttempt: nil) == "Stopped waiting")
        boot.shutdownID = UUID()
        boot.shutdownFailure = "Guest busy"
        #expect(boot.shutdownFailure(ignoringAttempt: previous) == "Guest busy")
    }

    @Test func xcodeApprovalAttentionIsScopedToItsBootAndClearsAfterApproval() throws {
        let vm = UUID()
        let job = UUID()
        var boot = VMBoot(id: UUID(), networkConnected: false)
        boot.lastGuestContact = ProcessInfo.processInfo.systemUptime
        boot.installer = .init(request: job, item: String(repeating: "a", count: 64), phase: .attention)
        let request = try #require(boot.attention(for: vm).first)
        #expect(request.id.vm == vm && request.id.boot == boot.id && request.id.workflow == job)
        #expect(request.actionable && request.id.reason == .installation)
        boot.lastGuestContact = nil
        #expect(boot.attention(for: vm).isEmpty)
        #expect(boot.installer?.phase == .attention)
        boot.lastGuestContact = ProcessInfo.processInfo.systemUptime
        #expect(boot.attention(for: vm) == [request])
        boot.installer?.phase = .installing
        #expect(boot.attention(for: vm).isEmpty)
    }

    @Test func expiresGuestAttentionWithoutErasingShutdownOrSavedWork() throws {
        let vm = UUID()
        let job = UUID()
        var boot = VMBoot(id: UUID(), networkConnected: false)
        boot.lastGuestContact = ProcessInfo.processInfo.systemUptime
        boot.xcodeFirstLaunch = job
        boot.packageAttention = [UUID(): "Check installation"]
        boot.shutdown = .waiting
        boot.shutdownID = UUID()
        boot.shutdownHint = "Shutdown unconfirmed"
        let active = boot.attention(for: vm)
        #expect(active.count == 3)
        boot.lastGuestContact = nil
        #expect(boot.attention(for: vm) == active.filter { $0.id.reason == .shutdown })
        #expect(boot.xcodeFirstLaunch == job)
        boot.lastGuestContact = ProcessInfo.processInfo.systemUptime
        #expect(boot.attention(for: vm) == active)
        boot.xcodeFirstLaunch = nil
        #expect(boot.attention(for: vm).count == 2)
    }

    @Test func ignoresStaleAttentionActionsAndScopesStopWaitingToOneShutdown() throws {
        try withRuntime { runtime in
            let vm = runtime.record.id
            var boot = VMBoot(id: UUID(), networkConnected: false)
            let session = runtime.session(boot.id)
            try FileManager.default.createDirectory(at: session, withIntermediateDirectories: false)
            let runner = try VMFileLock(at: runtime.lock)
            let lock = try VMFileLock(at: session.appending(path: "session.lock"))
            defer {
                lock.release()
                runner.release()
            }
            boot.shutdown = .forceAvailable
            boot.shutdownID = UUID()
            boot.shutdownHint = "Waiting for macOS"
            boot.lastGuestContact = ProcessInfo.processInfo.systemUptime
            boot.installer = .init(request: UUID(), item: "proof", phase: .attention)
            try runtime.library.write(boot, to: runtime.statusFile)
            let requests = boot.attention(for: vm)
            let installer = try #require(requests.first { $0.id.reason == .installation })
            let shutdown = try #require(requests.first { $0.id.reason == .shutdown })
            try runtime.stopWaiting(shutdown.id)
            #expect(FileManager.default.fileExists(atPath: runtime.stopWaitingFile(shutdown.id).path))
            let other = try #require(boot.attention(for: UUID()).first)
            try runtime.openAttention(other.id.notificationID)
            let file = runtime.attentionFile(installer.id)
            #expect(!FileManager.default.fileExists(atPath: file.path))
            try runtime.openAttention(installer.id.notificationID)
            #expect(FileManager.default.fileExists(atPath: file.path))
            try FileManager.default.removeItem(at: file)
            boot.installer?.phase = .verifying
            boot.shutdownID = UUID()
            try runtime.library.write(boot, to: runtime.statusFile)
            try runtime.openAttention(installer.id.notificationID)
            #expect(!FileManager.default.fileExists(atPath: file.path))
            try runtime.openAttention(installer.id.notificationID, includeWaiting: true)
            #expect(!FileManager.default.fileExists(atPath: file.path))
            #expect(throws: AgentVMError.self) { try runtime.stopWaiting(shutdown.id) }
            let next = try #require(boot.attention(for: vm).first)
            #expect(!FileManager.default.fileExists(atPath: runtime.stopWaitingFile(next.id).path))
            lock.release()
            try runtime.openAttention(next.id.notificationID)
            #expect(!FileManager.default.fileExists(atPath: runtime.attentionFile(next.id).path))
        }
    }

    @Test func discoversNestedApplicationsWithoutDescendingIntoBundles() throws {
        try withRuntime { runtime in
            let root = runtime.directory
            let first = root.appending(path: "Product/Example.app")
            let second = root.appending(path: "Tools/Utility.app")
            for app in [first, second] {
                let helper = app.appending(path: "Contents/Helpers/Helper.app")
                try FileManager.default.createDirectory(at: helper, withIntermediateDirectories: true)
            }
            let choices = try GuestInstallerTree.applications(in: root)
            #expect(choices.map(\.lastPathComponent) == ["Example.app", "Utility.app"])
        }
    }

    @Test func catalogStagesOneApplicationAndRejectsEscapingLinks() throws {
        try withRuntime { runtime in
            let files = FileManager.default
            let store = VMInstallerLibrary(library: runtime.library)
            let app = runtime.library.root.appending(path: "Example.app")
            let executable = app.appending(path: "Contents/MacOS/Example")
            try files.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1, 2, 3]).write(to: executable)
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
            let plist = [
                "CFBundleIdentifier": "local.example", "CFBundleExecutable": "Example",
                "CFBundleShortVersionString": "1.2.3",
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
            try data.write(to: app.appending(path: "Contents/Info.plist"))
            let link = app.appending(path: "Contents/Link")
            try files.createSymbolicLink(atPath: link.path, withDestinationPath: "MacOS/Example")
            let item = try store.importInstaller(app)
            #expect(item.kind == .app && item.version == "1.2.3")
            try files.removeItem(at: link)
            try files.createSymbolicLink(at: link, withDestinationURL: runtime.library.root)
            #expect(throws: GuestDeveloperToolsError.self) { try store.importInstaller(app) }
            let stage = runtime.directory.appending(path: "stage")
            try files.createDirectory(at: stage, withIntermediateDirectories: false)
            let media = try store.stage(item.id, at: stage)
            let tree = try GuestInstallerTree(stage.appending(path: media.fileName))
            #expect(tree.digest == media.digest)
            #expect(try store.catalog() == [item])
        }
    }

    @Test func protectsOnlyThePrivateXcodeCopyBeforePlacement() throws {
        try withRuntime { runtime in
            let files = FileManager.default
            let app = runtime.directory.appending(path: "Verified-Xcode.app")
            let executable = app.appending(path: GuestXcodeSetup.executablePath)
            let outside = runtime.directory.appending(path: "outside")
            let link = app.appending(path: "link")
            try files.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: executable)
            try Data().write(to: outside)
            try files.setAttributes([.posixPermissions: 0o775], ofItemAtPath: executable.path)
            try files.setAttributes([.posixPermissions: 0o666], ofItemAtPath: outside.path)
            try files.createSymbolicLink(at: link, withDestinationURL: outside)
            let grant = Process()
            grant.executableURL = URL(filePath: "/bin/chmod")
            grant.arguments = ["+a", "everyone allow write", executable.path]
            try grant.run()
            grant.waitUntilExit()
            try #require(grant.terminationStatus == 0)
            #expect(throws: GuestDeveloperToolsError.self) { try GuestXcodeSetup.verifyExecutablePath(app) }
            try GuestXcodeSetup.protectCopy(app)
            #expect(try files.destinationOfSymbolicLink(atPath: link.path) == outside.path)
            let attributes = try files.attributesOfItem(atPath: executable.path)
            #expect(attributes[.posixPermissions] as? Int == 0o755)
            let original = try files.attributesOfItem(atPath: outside.path)
            #expect(original[.posixPermissions] as? Int == 0o666)
            try files.setAttributes([.posixPermissions: 0o4755], ofItemAtPath: executable.path)
            #expect(throws: GuestDeveloperToolsError.self) { try GuestXcodeSetup.protectCopy(app) }
            try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
            let destination = runtime.directory.appending(path: "Xcode.app")
            #expect(throws: GuestDeveloperToolsError.self) {
                try GuestXcodeSetup.place(app, at: destination) { throw GuestDeveloperToolsError("Expired request") }
            }
            #expect(!files.fileExists(atPath: destination.path) && files.fileExists(atPath: app.path))
            #expect(throws: GuestDeveloperToolsError.self) {
                try GuestXcodeSetup.place(app, at: outside) {}
            }
            #expect(try Data(contentsOf: outside).isEmpty)
            try files.linkItem(at: outside, to: app.appending(path: "hardlink"))
            #expect(throws: GuestDeveloperToolsError.self) { try GuestXcodeSetup.protectCopy(app) }
            try files.removeItem(at: executable)
            try files.createSymbolicLink(at: executable, withDestinationURL: outside)
            #expect(throws: GuestDeveloperToolsError.self) { try GuestXcodeSetup.verifyExecutablePath(app) }
            try files.removeItem(at: executable)
            try Data().write(to: executable)
            try files.setAttributes([.posixPermissions: 0o666], ofItemAtPath: executable.path)
            #expect(throws: GuestDeveloperToolsError.self) { try GuestXcodeSetup.verifyExecutablePath(app) }
        }
    }

    @Test func xcodeSetupRequiresTheSameSignedBuildBeforeEachStep() throws {
        let build = GuestXcodeBuild(version: "27.3", build: "27C47", codeHash: String(repeating: "e", count: 40))
        var steps: [GuestXcodeSetup.Step] = []
        var commands: [[String]] = []
        let version = "Xcode 27.3\nBuild version 27C47\n"
        try GuestXcodeSetup.complete(
            build, verify: { build }, progress: { steps.append($0) },
            runtimeVersion: { version }, run: { commands.append($0) })
        #expect(steps == [.agreement, .components, .verifying])
        #expect(commands == [["-license", "accept"], ["-runFirstLaunch"]])
        let other = GuestXcodeBuild(version: build.version, build: "27C48", codeHash: build.codeHash)
        commands.removeAll()
        #expect(throws: GuestDeveloperToolsError.self) {
            try GuestXcodeSetup.complete(
                build, verify: { commands.isEmpty ? build : other }, progress: { _ in },
                runtimeVersion: { version }, run: { commands.append($0) })
        }
        #expect(commands == [["-license", "accept"]])
        steps.removeAll()
        #expect(throws: GuestDeveloperToolsError.self) {
            try GuestXcodeSetup.complete(
                build, verify: { build }, progress: { steps.append($0) }, runtimeVersion: { version },
                run: { _ in throw GuestDeveloperToolsError("Canceled") })
        }
        #expect(steps == [.agreement])
        commands.removeAll()
        let revoked = GuestDeveloperToolsError("The Guest session ended.")
        do {
            try GuestXcodeSetup.complete(
                build, verify: { build }, progress: { _ in }, authorize: { throw revoked },
                runtimeVersion: { version }, run: { commands.append($0) })
            Issue.record("An expired authorization started Xcode setup.")
        } catch {
            #expect(error.localizedDescription == revoked.localizedDescription)
        }
        #expect(throws: GuestDeveloperToolsError.self) {
            try GuestXcodeSetup.complete(
                build, verify: { build }, progress: { _ in }, runtimeVersion: { "Xcode 27.3\nBuild version 27C48" },
                run: { commands.append($0) })
        }
        #expect(throws: GuestDeveloperToolsError.self) {
            try GuestXcodeSetup.complete(
                build, verify: { build }, progress: { _ in },
                runtimeVersion: { throw GuestDeveloperToolsError("Native verification timed out.") },
                run: { commands.append($0) })
        }
        #expect(commands.isEmpty)
    }

    @Test func localFormatsPreserveToolRequestsAndExcludeRestoreImages() throws {
        try withRuntime { runtime in
            let store = VMInstallerLibrary(library: runtime.library)
            try store.prepare()
            let names = [
                "Example.zip", "Example.dmg", "Example.pkg", "Homebrew.pkg", "Xcode.xip",
                "Command_Line_Tools.dmg", "Manual.txt", "macOS.ipsw",
            ]
            for name in names { try Data([1, 2]).write(to: store.directory.appending(path: name)) }
            let items = try store.catalog()
            #expect(items.count == 7)
            #expect(items.filter { $0.kind.tool != nil }.count == 3)
            let clt = try #require(items.first { $0.kind == .commandLineTools })
            let request = UUID()
            let folder = runtime.directory.appending(path: request.uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let media = try store.stage(clt.id, at: folder, request: request)
            let job = try GuestDeveloperToolsJob.read(from: folder, id: request).job
            #expect(job.selectedTools == [.commandLineTools] && job.usesSavedAdministrator == nil)
            #expect(job.media.first?.digest == media.digest)
            #expect(media.matches(job))
            let unauthorized = GuestDeveloperToolsJob(id: request, media: job.media, usesSavedAdministrator: true)
            #expect(!media.matches(unauthorized))
            let xcode = try #require(items.first { $0.kind == .xcode })
            let approved = UUID()
            let destination = runtime.directory.appending(path: approved.uuidString)
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
            #expect(throws: AgentVMError.self) {
                try store.stage(xcode.id, at: destination, request: approved, xcodeAgreement: clt.id)
            }
            let archive = try store.stage(xcode.id, at: destination, request: approved, xcodeAgreement: xcode.id)
            var manifest = try GuestDeveloperToolsJob.read(from: destination, id: approved).job
            #expect(archive.matches(manifest) && manifest.xcodeAgreement == archive.digest)
            manifest.xcodeAgreement = nil
            #expect(!archive.matches(manifest))
            manifest.xcodeAgreement = clt.id
            #expect(!manifest.isValid)
        }
    }

    @Test func inventoryReflectsManualApplicationChangesAndSkipsLinks() throws {
        try withRuntime { runtime in
            let root = runtime.library.root
            let app = root.appending(path: "Demo.app")
            let info = app.appending(path: "Contents/Info.plist")
            let files = FileManager.default
            try files.createDirectory(at: info.deletingLastPathComponent(), withIntermediateDirectories: true)
            let plist = ["CFBundleIdentifier": "local.demo", "CFBundleShortVersionString": "1.0"]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
            try data.write(to: info)
            try files.createSymbolicLink(at: root.appending(path: "Other.app"), withDestinationURL: app)
            let observed = try GuestSoftwareInventory.applications(in: [root])
            #expect(observed == [.init(id: "local.demo", name: "Demo", version: "1.0")])
            try files.removeItem(at: app)
            #expect(try GuestSoftwareInventory.applications(in: [root]).isEmpty)
        }
    }

    @Test func abandonedInstallerRequestsReleaseOnlyTheirOwnMediaAndAllowRetry() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let library = VMLibrary(root: root)
        defer { try? FileManager.default.removeItem(at: root) }
        try library.prepare()
        let catalog = VMInstallerLibrary(library: library)
        let archive = root.appending(path: GuestCodexReleaseArchive.filename)
        let files = ["bin/codex", "bin/codex-code-mode-host", "codex-path/rg", "codex-package.json"]
        for name in files {
            let target = root.appending(path: name)
            try FileManager.default.createDirectory(
                at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            let json = #"{"version":"0.9.0","target":"aarch64-apple-darwin","variant":"codex"}"#
            try Data(json.utf8).write(to: target)
        }
        let tar = Process()
        tar.executableURL = URL(filePath: "/usr/bin/tar")
        tar.currentDirectoryURL = root
        tar.arguments = ["-czf", archive.path] + files
        try tar.run()
        tar.waitUntilExit()
        try #require(tar.terminationStatus == 0)
        let item = try catalog.importInstaller(archive)
        let storage = VMInstallerStorage(catalog: catalog, session: root.appending(path: "session"))
        try storage.prepare()
        let session = GuestShutdown.Session(guestBoot: UUID(), user: 501, app: UUID())
        var current: GuestShutdown.Session? = session
        let store = VMInstallationQueueStore(library: library, vm: UUID())
        try FileManager.default.createDirectory(at: library.instance(store.vm), withIntermediateDirectories: false)
        let service = VMInstallerService(
            storage: storage, current: { current }, queue: store, boot: UUID(), report: { _ in })
        let stage = storage.setup.appending(path: "installers")
        let direct = GuestInstallerWire.Operation.prepare(request: UUID(), item: item.id)
        guard case .failed = await service.handle(.init(session: session, operation: direct)) else {
            Issue.record("A request without a queue attempt was accepted.")
            return
        }
        try store.update { try $0.edit(.install(item), revision: $0.revision) }
        let poll = GuestInstallerWire.Request(session: session, operation: .poll)
        guard case .install(let request, let offered) = await service.handle(poll) else {
            Issue.record("The Manager request did not reach Guest.")
            return
        }
        #expect(offered == item)
        let wrong = GuestInstallerWire.Operation.prepare(
            request: request, item: String(repeating: "a", count: 64))
        guard case .failed = await service.handle(.init(session: session, operation: wrong)) else {
            Issue.record("The runner accepted a different selection.")
            return
        }
        service.observe(session, at: .now + .seconds(31))
        #expect(!service.busy)
        let late = GuestInstallerWire.Operation.prepare(request: request, item: item.id)
        guard case .failed = await service.handle(.init(session: session, operation: late)) else {
            Issue.record("The runner accepted an expired Manager request.")
            return
        }
        let jobID = try #require(try store.read().jobs.first?.id)
        for index in 0..<3 {
            try store.update { try $0.edit(.check(jobID), revision: $0.revision) }
            guard case .check(let job, let attempt, let check, _) = await service.handle(poll) else {
                Issue.record("Expected readback before retry.")
                return
            }
            let observation = GuestInstallerWire.Operation.checked(
                job: job, attempt: attempt, check: check, result: .absent)
            guard case .accepted = await service.handle(.init(session: session, operation: observation)) else {
                Issue.record("The recovery check was rejected.")
                return
            }
            try store.update { try $0.edit(.retry(jobID), revision: $0.revision) }
            guard case .install(let id, let selected) = await service.handle(poll), selected == item else {
                Issue.record("No queued retry was offered.")
                return
            }
            let reply = await service.handle(.init(session: session, operation: .prepare(request: id, item: item.id)))
            guard case .ready = reply else {
                Issue.record("The retry did not stage the installer.")
                return
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: stage.path) == [id.uuidString])
            if index == 0 {
                service.observe(nil, at: .now + .seconds(301))
            } else if index == 1 {
                service.observe(.init(guestBoot: session.guestBoot, user: session.user, app: UUID()))
            } else {
                current = nil
                let release = GuestInstallerWire.Request(session: session, operation: .release(request: id))
                for _ in 0..<2 {
                    guard case .accepted = await service.handle(release) else {
                        Issue.record("Release failed")
                        return
                    }
                }
                let result = GuestInstallerWire.Operation.finish(request: id, version: item.version)
                _ = await service.handle(.init(session: session, operation: result))
            }
            #expect(!service.busy)
            #expect(try FileManager.default.contentsOfDirectory(atPath: stage.path).isEmpty)
        }
        current = session
        guard case .failed = await service.handle(.init(session: session, operation: late)) else {
            Issue.record("The runner accepted a replayed Manager request.")
            return
        }
        await service.stop()
    }

    @Test func typedImportsKeepTheirProductAcrossRescansAndRejectWrongFormats() throws {
        try withRuntime { runtime in
            let library = VMInstallerLibrary(library: runtime.library)
            let source = runtime.library.root.appending(path: "Renamed.pkg")
            try Data("invalid".utf8).write(to: source)
            #expect(throws: AgentVMError.self) { try library.importInstaller(source, tool: .homebrew) }
            try Data("xar!fixture".utf8).write(to: source)
            #expect(throws: GuestDeveloperToolsError.self) { try library.importInstaller(source, tool: .xcode) }
            let first = try library.importInstaller(source, tool: .homebrew)
            let second = try library.importInstaller(source, tool: .homebrew)
            let clt = try library.importInstaller(source, tool: .commandLineTools)
            let generic = try library.importInstaller(source)
            #expect(first.kind == .homebrew && second.kind == .homebrew && first.id != second.id)
            #expect(clt.kind == .commandLineTools && generic.kind == .pkg)
            #expect(try library.catalog().map(\.id).sorted() == [first, second, clt, generic].map(\.id).sorted())
            let directory = runtime.library.root.appending(path: "stage")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            let id = UUID()
            let media = try library.stage(first.id, at: directory, request: id)
            let job = try GuestDeveloperToolsJob.read(from: directory, id: id).job
            #expect(media.matches(job) && job.selectedTools == [.homebrew])
            #expect(job.usesSavedAdministrator != true)

            let archive = runtime.library.root.appending(path: "Xcode.xip")
            try Data("xar!fixture".utf8).write(to: archive)
            let xcode = try library.importInstaller(archive)
            let items = try library.catalog()
            #expect(xcode.kind == .xcode)
            #expect(GuestInstallerPicker.selected(in: items, product: nil, id: xcode.id) == nil)
            #expect(GuestInstallerPicker.selected(in: items, product: .xcode, id: xcode.id) == xcode)
        }
    }

    @Test func managedCodexSelectionSurvivesImportAndRejectsStaleFinderEntries() throws {
        try withRuntime { runtime in
            let files = FileManager.default
            let library = VMInstallerLibrary(library: runtime.library)
            let archive = runtime.library.root.appending(path: GuestCodexReleaseArchive.filename)
            let manifest = runtime.library.root.appending(path: "codex-package.json")
            let members = ["bin/codex", "bin/codex-code-mode-host", "codex-path/rg"]
            for name in members {
                let target = runtime.library.root.appending(path: name)
                try files.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data([1]).write(to: target)
            }
            func writeArchive(_ version: String, complete: Bool = true) throws {
                let data = try JSONEncoder().encode([
                    "version": version, "target": "aarch64-apple-darwin", "variant": "codex",
                ])
                try data.write(to: manifest)
                let tar = Process()
                tar.executableURL = URL(filePath: "/usr/bin/tar")
                tar.currentDirectoryURL = runtime.library.root
                tar.arguments = ["-czf", archive.path, manifest.lastPathComponent]
                if complete { tar.arguments?.append(contentsOf: members) }
                try tar.run()
                tar.waitUntilExit()
                try #require(tar.terminationStatus == 0)
            }
            try writeArchive("0.9.0", complete: false)
            #expect(throws: GuestDeveloperToolsError.self) { try library.importInstaller(archive) }
            try writeArchive("0.9.0")
            let first = try library.importInstaller(archive)
            let second = try library.importInstaller(archive)
            try #require(first.id != second.id)
            try writeArchive("0.10.0")
            let extra = library.directory.appending(path: "Finder")
            try files.createDirectory(at: extra, withIntermediateDirectories: false)
            let added = extra.appending(path: archive.lastPathComponent)
            try files.copyItem(at: archive, to: added)
            try files.copyItem(at: archive, to: extra.appending(path: ".import-codex.tar.gz"))
            try files.createSymbolicLink(at: extra.appending(path: "codex-link.tar.gz"), withDestinationURL: archive)
            try files.removeItem(at: archive)
            let items = try library.catalog()
            #expect(items.contains(first) && items.contains(second))
            #expect(items.map(\.version) == ["0.10.0", "0.9.0", "0.9.0"])
            let folder = runtime.directory.appending(path: "stage")
            try files.createDirectory(at: folder, withIntermediateDirectories: false)
            let media = try library.stage(first.id, at: folder)
            #expect(media.isValid && media.bytes == first.bytes)
            _ = try GuestInstallerFile(media, in: folder)
            try writeArchive("0.11.0")
            try Data(contentsOf: archive).write(to: added)
            #expect(throws: AgentVMError.self) { try library.stage(items[0].id, at: folder) }
            try files.removeItem(at: added)
            #expect(throws: AgentVMError.self) { try library.stage(items[0].id, at: folder) }
            #expect(throws: AgentVMError.self) { try library.stage("../outside", at: folder) }
            #expect(try library.catalog().count == 2)
        }
    }

    @Test func validatesRefreshInstallerStartupAndRejectsTemporaryTestRuns() throws {
        try withRuntime { runtime in
            var draft = runtime.record
            let revision = UUID()
            draft.refreshSourceRevisionID = revision
            let refresh = VMRuntime(library: runtime.library, record: draft)
            #expect(!draft.isCloneSource)
            try refresh.checkInstallerStartup(requirement: .normal)

            var testRecord = runtime.record
            testRecord.temporaryTest = true
            testRecord.baseRevisionID = revision
            let temporaryTest = VMRuntime(library: runtime.library, record: testRecord)
            #expect(throws: AgentVMError.self) {
                try temporaryTest.checkInstallerStartup(requirement: .normal)
            }
        }
    }

    @Test func additionalFilesDoNotBlockQueuedSoftware() throws {
        try withRuntime { runtime in
            let source = runtime.library.root.appending(path: "notes.txt")
            try Data([1]).write(to: source)
            let queue = runtime.installationQueue
            try queue.update { try $0.edit(.installOnline(.codex), revision: $0.revision) }
            let before = try queue.read()
            try runtime.checkInstallerStartup(requirement: .normal)
            let run = VMDeveloperToolsRun(runtime: runtime, id: UUID())
            let identity = try run.prepare(additionalFiles: [source])
            defer { try? run.removeMedia(matching: identity) }
            let manifest = try GuestDeveloperToolsJob.read(from: run.directory, id: run.id).job
            #expect(manifest.isAdditionalFilesOnly && manifest.selectedTools.isEmpty)
            #expect(try queue.read() == before)
            #expect(before.next(connected: true)?.onlineTool == .codex)
        }
    }

    @Test func fullCodexArchiveAcceptsOnlyBoundedRegularPackageMembers() throws {
        typealias Archive = GuestCodexReleaseArchive
        let standard = """
            drwxr-xr-x  0 runner staff       0 Dec 23 02:26 bin/
            -rwxr-xr-x  0 runner staff 302923248 Dec 23 02:26 bin/codex
            -rwxr-xr-x  0 runner staff  59711888 Dec 23 02:26 bin/codex-code-mode-host
            -rw-r--r--  0 runner staff       241 Dec 23 02:26 codex-package.json
            -rwxr-xr-x  0 runner staff   3849760 Dec 23 02:26 codex-path/rg
            """
        let members = try Archive.members(Data(standard.utf8))
        #expect(members.count == 4)
        #expect(members.first?.bytes == 302_923_248)
        #expect(members.first?.signed == true)
        let invalid = [
            "lrwxr-xr-x 0 runner staff 0 Dec 23 02:26 bin/link -> ../other",
            "-rw-r--r-- 0 runner staff 5 Dec 23 02:26 ../outside",
            "-rw-r--r-- 0 runner staff 5 Dec 23 02:26 codex-package.json",
            "-rw-r--r-- 0 runner staff 5 Dec 23 02:26 codex-resources/voice/lib/../bad.dylib",
            "-rw-r--r-- 0 runner staff 800000000 Dec 23 02:26 bin/codex-exec-server",
        ]
        for entry in invalid {
            #expect(throws: GuestDeveloperToolsError.self) {
                try Archive.members(Data((standard + "\n" + entry).utf8))
            }
        }
        let missingHelper = standard.replacingOccurrences(of: "bin/codex-code-mode-host", with: "bin/codex-exec-server")
        #expect(throws: GuestDeveloperToolsError.self) { try Archive.members(Data(missingHelper.utf8)) }
    }

    @Test func codexExecutorRequiresVerificationEvenIfTheManifestOmitsIt() throws {
        typealias Archive = GuestCodexReleaseArchive
        #expect(try Archive.requiresServerCheck(declared: nil, present: true))
        #expect(try Archive.requiresServerCheck(declared: Archive.serverPath, present: false))
        #expect(try !Archive.requiresServerCheck(declared: nil, present: false))
        #expect(throws: GuestDeveloperToolsError.self) {
            try Archive.requiresServerCheck(declared: "../other", present: true)
        }
    }

    @Test func codexArchiveListingRequiresOnlyTheExpectedExecutable() {
        let entry = GuestCodexReleaseArchive.executable
        #expect(GuestCodexReleaseArchive.matchesListing(Data("\(entry)\n".utf8)))
        #expect(GuestCodexReleaseArchive.matchesListing(Data("\(entry)\nadditional-file\n".utf8)) == false)
        #expect(GuestCodexReleaseArchive.matchesListing(Data("../\(entry)\n".utf8)) == false)
    }

    @Test func sharesAdditionalFilesWithoutCreatingAnInstallJob() throws {
        try withRuntime { runtime in
            let source = runtime.library.root.appending(path: "Manual.pkg")
            let data = Data("manual file fixture".utf8)
            try data.write(to: source)
            let run = VMDeveloperToolsRun(runtime: runtime, id: UUID())
            let identity = try run.prepare(additionalFiles: [source])
            let manifest = try GuestDeveloperToolsJob.read(from: run.directory, id: run.id).job
            let additional = run.directory.appending(path: "Additional Files")
            #expect(manifest.media.isEmpty && manifest.hasAdditionalFiles == true)
            #expect(GuestDeveloperToolsJob.additionalFilesDirectory(in: run.directory)?.path == additional.path)
            #expect(try FileManager.default.contentsOfDirectory(atPath: additional.path) == ["Manual.pkg"])
            #expect(try Data(contentsOf: additional.appending(path: "Manual.pkg")) == data)
            try run.removeMedia(matching: identity)
            #expect(!FileManager.default.fileExists(atPath: run.directory.path))
            #expect(try Data(contentsOf: source) == data)
        }
    }

    @Test func stagesOwnedReadOnlyFoldersAndPreservesNestedLinks() throws {
        try withRuntime { runtime in
            let source = runtime.library.root.appending(path: "Resources", directoryHint: .isDirectory)
            let nested = source.appending(path: "Nested", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
            let document = nested.appending(path: "setup.txt")
            let bytes = Data("installer resources".utf8)
            try bytes.write(to: document)
            try FileManager.default.createSymbolicLink(
                atPath: source.appending(path: "Read Me").path,
                withDestinationPath: "Nested/setup.txt")
            try #require(chmod(nested.path, 0o555) == 0 && chmod(source.path, 0o555) == 0)
            defer {
                _ = chmod(source.path, 0o700)
                _ = chmod(nested.path, 0o700)
            }
            let run = VMDeveloperToolsRun(runtime: runtime, id: UUID())
            let identity = try run.prepare(additionalFiles: [source])
            let staged = run.directory.appending(path: "Additional Files/Resources", directoryHint: .isDirectory)
            #expect(try Data(contentsOf: staged.appending(path: "Nested/setup.txt")) == bytes)
            let link = staged.appending(path: "Read Me")
            let target = try FileManager.default.destinationOfSymbolicLink(atPath: link.path)
            #expect(target == "Nested/setup.txt")
            var stagedNested = stat()
            try #require(lstat(staged.appending(path: "Nested").path, &stagedNested) == 0)
            #expect(stagedNested.st_mode & 0o777 == 0o700)
            try run.removeMedia(matching: identity)
            #expect(!FileManager.default.fileExists(atPath: run.directory.path))
            #expect(try Data(contentsOf: document) == bytes)
            var original = stat()
            try #require(lstat(source.path, &original) == 0)
            #expect(original.st_mode & 0o777 == 0o555)
        }
    }

    @Test func rejectsAFolderWithAFIFOAndRetiresThePartialShare() throws {
        try withRuntime { runtime in
            let source = runtime.library.root.appending(path: "Resources", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
            try #require(mkfifo(source.appending(path: "pipe").path, 0o600) == 0)
            let run = VMDeveloperToolsRun(runtime: runtime, id: UUID())
            #expect(throws: AgentVMError.self) { try run.prepare(additionalFiles: [source]) }
            #expect(!FileManager.default.fileExists(atPath: run.directory.path))
        }
    }

    @Test func keepsDisabledFilesInTheDraftAndOutOfTheSelection() {
        let extra = URL(filePath: "/tmp/Resources", directoryHint: .isDirectory)
        var draft = VMInstallerDraft(.init(tools: [:], additionalFiles: [extra]))
        draft.includesAdditionalFiles = false
        #expect(draft.additionalFiles == [extra] && draft.selection.isEmpty)
        draft.includesAdditionalFiles = true
        #expect(draft.selection.additionalFiles == [extra])
    }

    @Test func additionalFilesShortcutRequiresTheManifestAndAnActualFolder() throws {
        try withRuntime { runtime in
            let share = runtime.directory.appending(path: "installer-share")
            let additional = share.appending(path: GuestDeveloperToolsJob.additionalFilesName)
            try FileManager.default.createDirectory(at: additional, withIntermediateDirectories: true)
            #expect(GuestDeveloperToolsJob.additionalFilesDirectory(in: share) == nil)
            let job = GuestDeveloperToolsJob(id: UUID(), media: [], hasAdditionalFiles: true)
            try runtime.library.write(job, to: share.appending(path: GuestDeveloperToolsJob.filename))
            #expect(GuestDeveloperToolsJob.additionalFilesDirectory(in: share)?.path == additional.path)
            try FileManager.default.removeItem(at: additional)
            try FileManager.default.createSymbolicLink(at: additional, withDestinationURL: runtime.directory)
            #expect(GuestDeveloperToolsJob.additionalFilesDirectory(in: share) == nil)
        }
    }

    @Test func rejectsMixedStartupMedia() throws {
        let media = GuestDeveloperToolsJob.Media(
            tool: .commandLineTools, format: "dmg", bytes: 42, digest: String(repeating: "a", count: 64))
        let job = GuestDeveloperToolsJob(id: UUID(), media: [media], hasAdditionalFiles: true)
        #expect(!job.isAdditionalFilesOnly)
    }

    @Test func preservesInstallerChoicesInRestoreOptionsAndChecksGuestSupport() throws {
        try withRuntime { runtime in
            let extra = runtime.library.root.appending(path: "extra.txt")
            let media = runtime.library.root.appending(path: "Xcode.xip")
            try Data().write(to: extra)
            try Data("Xcode fixture".utf8).write(to: media)
            let selection = VMInstallerSelection(tools: [.xcode: media], additionalFiles: [extra])
            var options = VMCreation()
            let legacy = try JSONEncoder().encode(options)
            #expect(try JSONDecoder().decode(VMCreation.self, from: legacy).installers == nil)
            options.installers = selection
            let saved = try JSONEncoder().encode(options)
            #expect(try JSONDecoder().decode(VMCreation.self, from: saved).installers == selection)
            #expect(throws: AgentVMError.self) { try selection.validate(guestMajor: 15, sharedFolders: []) }
            #expect(throws: AgentVMError.self) { try selection.validate(guestMajor: 14, sharedFolders: []) }
            let filesOnly = VMInstallerSelection(tools: [:], additionalFiles: [extra])
            try filesOnly.validate(guestMajor: 13, sharedFolders: [])
            #expect(throws: AgentVMError.self) { try filesOnly.validate(guestMajor: 12, sharedFolders: []) }
        }
    }

    @Test func rejectsAReplacedInstallerPathAfterDigestVerification() throws {
        try withRuntime { runtime in
            let original = runtime.library.root.appending(path: "CLT.dmg")
            let bytes = Data("koly".utf8) + Data(repeating: 0, count: 508)
            try bytes.write(to: original)
            let catalog = VMInstallerLibrary(library: runtime.library)
            let item = try catalog.importInstaller(original, tool: .commandLineTools)
            let folder = runtime.directory.appending(path: "media")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let request = UUID()
            _ = try catalog.stage(item.id, at: folder, request: request)
            let job = try GuestDeveloperToolsJob.read(from: folder, id: request).job
            let media = try #require(job.media.first)
            let verified = try GuestInstallerFile(media, in: folder)
            let staged = try verified.checkedURL()
            try bytes.write(to: staged, options: .atomic)
            #expect(throws: GuestDeveloperToolsError.self) { try verified.checkedURL() }
        }
    }

    @Test func rejectsAdditionalFileAliasesConflictingNamesAndTheStagingAncestor() throws {
        try withRuntime { runtime in
            let first = runtime.library.root.appending(path: "notes.txt")
            let secondFolder = runtime.directory
            let second = secondFolder.appending(path: "Notes.txt")
            let alias = runtime.library.root.appending(path: "alias.txt")
            let aliasFolder = runtime.library.root.appending(path: "Alias Folder")
            try Data().write(to: first)
            try Data().write(to: second)
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: first)
            try FileManager.default.createSymbolicLink(
                at: aliasFolder, withDestinationURL: secondFolder.deletingLastPathComponent())
            let aliasedAncestor = aliasFolder.appending(path: secondFolder.lastPathComponent)
            let run = VMDeveloperToolsRun(runtime: runtime, id: UUID())
            #expect(throws: AgentVMError.self) { try run.prepare(additionalFiles: [first, second]) }
            #expect(throws: AgentVMError.self) { try run.prepare(additionalFiles: [alias]) }
            #expect(throws: AgentVMError.self) { try run.prepare(additionalFiles: [secondFolder]) }
            #expect(throws: AgentVMError.self) { try run.prepare(additionalFiles: [aliasedAncestor]) }
            #expect(!FileManager.default.fileExists(atPath: run.directory.path))
        }
    }

    @Test func preservesAnExistingInstallersShareOnAnOrdinaryBoot() throws {
        try withRuntime { runtime in
            let userShare = try VMSharedFolder(directory: runtime.library.root, name: "agentvm installers")
            let configuration = VZVirtualMachineConfiguration()
            try GuestSetupShare.attach(to: configuration, sharedFolders: [userShare])
            let first = configuration.directorySharingDevices.first
            let device = try #require(first as? VZVirtioFileSystemDeviceConfiguration)
            let share = try #require(device.share as? VZMultipleDirectoryShare)
            #expect(share.directories[userShare.name]?.url.path == userShare.path)
            #expect(throws: AgentVMError.self) {
                try GuestSetupShare.attach(
                    to: configuration, sharedFolders: [userShare], developerTools: runtime.directory)
            }
        }
    }

    @Test func rejectsAnUntrustedPackageEvenWithTheAppleIssuerName() {
        let trusted = """
            Package "Command Line Tools.pkg":
               Status: signed Apple Software
               Certificate Chain:
                1. Software Update
                2. Apple Software Update Certification Authority
                   SHA256 Fingerprint:
                     12 99 E9 BF E7 76 A2 9F F4 52 F8 C4 F5 E5 5F 3B
                     4D FD 29 34 34 9D D1 85 0B 82 74 F3 5C 71 74 5C
                   ------------------------------------------------------------
                3. Apple Root CA
            """
        #expect(GuestApplePackageTrust.isSoftwareUpdateSignature(trusted))
        let status = "signed Apple Software"
        let untrusted = trusted.replacingOccurrences(of: status, with: "not trusted")
        let differentIssuer = trusted.replacingOccurrences(of: "12 99 E9", with: "00 99 E9")
        #expect(!GuestApplePackageTrust.isSoftwareUpdateSignature(untrusted))
        #expect(!GuestApplePackageTrust.isSoftwareUpdateSignature(differentIssuer))
    }

    @Test func refusesToRemoveAReplacementMediaDirectory() throws {
        try withRuntime { runtime in
            let image = runtime.library.root.appending(path: "Example.dmg")
            try Data("fixture".utf8).write(to: image)
            let run = VMDeveloperToolsRun(runtime: runtime, id: UUID())
            let identity = try run.prepare(additionalFiles: [image])
            let moved = runtime.directory.appending(path: "moved-media")
            try FileManager.default.moveItem(at: run.directory, to: moved)
            try FileManager.default.createDirectory(
                at: run.directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            #expect(throws: AgentVMError.self) { try run.removeMedia(matching: identity) }
            #expect(FileManager.default.fileExists(atPath: run.directory.path))
        }
    }

    private func withRuntime(_ test: (VMRuntime) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let library = VMLibrary(root: root)
        defer { try? FileManager.default.removeItem(at: root) }
        try library.prepare()
        let record = VMRecord(
            id: UUID(), name: "Developer Tools Fixture", release: "27.3", build: "proof",
            diskGiB: 4, cpuCount: 4, memoryGiB: 8)
        let runtime = VMRuntime(library: library, record: record)
        try FileManager.default.createDirectory(at: runtime.directory, withIntermediateDirectories: false)
        try test(runtime)
    }
}
