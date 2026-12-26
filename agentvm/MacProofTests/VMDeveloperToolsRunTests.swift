import Darwin
import Foundation
import Testing
import Virtualization

@testable import AgentVM

@MainActor
struct VMDeveloperToolsRunTests {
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
        boot.xcodeApproval = job
        let request = try #require(boot.attention(for: vm).first)
        #expect(request.id.vm == vm && request.id.boot == boot.id && request.id.workflow == job)
        #expect(request.actionable && request.id.reason == .installation)
        boot.xcodeApproval = nil
        #expect(boot.attention(for: vm).isEmpty)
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

    @Test func xcodeSetupRequiresTheSameSignedBuildBeforeEachStep() throws {
        let build = GuestXcodeBuild(version: "27.3", build: "27C47", codeHash: String(repeating: "e", count: 40))
        var steps: [GuestXcodeSetup.Step] = []
        var commands: [[String]] = []
        try GuestXcodeSetup.complete(
            build, verify: { build }, progress: { steps.append($0) }, run: { commands.append($0) })
        #expect(steps == [.agreement, .components, .verifying])
        #expect(commands == [["-license", "accept"], ["-runFirstLaunch"]])
        let other = GuestXcodeBuild(version: build.version, build: "27C48", codeHash: build.codeHash)
        commands.removeAll()
        #expect(throws: GuestDeveloperToolsError.self) {
            try GuestXcodeSetup.complete(
                build, verify: { commands.isEmpty ? build : other }, progress: { _ in }, run: { commands.append($0) })
        }
        #expect(commands == [["-license", "accept"]])
        steps.removeAll()
        #expect(throws: GuestDeveloperToolsError.self) {
            try GuestXcodeSetup.complete(
                build, verify: { build }, progress: { steps.append($0) },
                run: { _ in throw GuestDeveloperToolsError("Canceled") })
        }
        #expect(steps == [.agreement])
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
        let service = VMInstallerService(storage: storage, current: { current }, report: { _ in })
        let stage = storage.setup.appending(path: "installers")
        try #require(service.request(item, session: session))
        #expect(!service.request(item, session: session))
        let poll = GuestInstallerWire.Request(session: session, operation: .poll)
        guard case .install(let request, let offered) = await service.handle(poll) else {
            Issue.record("The Manager request did not reach Guest.")
            return
        }
        #expect(offered == item)
        let wrong = GuestInstallerWire.Operation.prepare(
            request: request, item: String(repeating: "a", count: 64), fromManager: true)
        guard case .failed = await service.handle(.init(session: session, operation: wrong)) else {
            Issue.record("The runner accepted a different selection.")
            return
        }
        service.observe(session, at: .now + .seconds(31))
        #expect(!service.busy)
        let late = GuestInstallerWire.Operation.prepare(request: request, item: item.id, fromManager: true)
        guard case .failed = await service.handle(.init(session: session, operation: late)) else {
            Issue.record("The runner accepted an expired Manager request.")
            return
        }
        let first = UUID()
        let pending = Task {
            await service.handle(.init(session: session, operation: .prepare(request: first, item: item.id)))
        }
        while !service.busy { await Task.yield() }
        _ = await service.handle(.init(session: session, operation: .release(request: first)))
        _ = await pending.value
        #expect(!service.busy)
        #expect(try FileManager.default.contentsOfDirectory(atPath: stage.path).isEmpty)
        for index in 0..<3 {
            let id = UUID()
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

    @Test func newlyStagedRefreshToolsAreNotInterruptedBeforeTheRunnerPublishesItsBoot() throws {
        try withRuntime { runtime in
            var record = runtime.record
            record.refreshSourceRevisionID = UUID()
            let refresh = VMRuntime(library: runtime.library, record: record)
            let boot = UUID()
            let tools = VMDeveloperToolsRun(runtime: refresh, id: boot)
            let media = try tools.prepare([:], onlineTools: [.codex])
            defer { try? tools.removeMedia(matching: media) }
            #expect(VMDeveloperToolsRun.readStatus(in: refresh)?.phase == .interrupted)
            let job = try GuestDeveloperToolsJob.read(from: tools.directory, id: boot).job
            var run = try #require(try refresh.startRefreshRun(bootID: boot, installers: job))
            #expect(run.snapshot(shutdown: nil).refresh?.tools == .working)
            let result = GuestDeveloperToolsReport.Result(tool: .codex, version: "0.179")
            run.progress.recordTools(.init(jobID: boot, phase: .complete, results: [result]))
            #expect(run.snapshot(shutdown: nil).refresh?.tools == nil)
        }
    }

    @Test func validatesRefreshInstallerStartupAndRejectsTemporaryTestRuns() throws {
        try withRuntime { runtime in
            var draft = runtime.record
            let revision = UUID()
            draft.refreshSourceRevisionID = revision
            let refresh = VMRuntime(library: runtime.library, record: draft)
            #expect(!draft.isCloneSource)
            try refresh.checkInstallerStartup(automated: true, requirement: .normal)

            var testRecord = runtime.record
            testRecord.temporaryTest = true
            testRecord.baseRevisionID = revision
            let temporaryTest = VMRuntime(library: runtime.library, record: testRecord)
            #expect(throws: AgentVMError.self) {
                try temporaryTest.checkInstallerStartup(automated: true, requirement: .normal)
            }
        }
    }

    @Test func keepsPausedQueueIntactWhenStartingDeveloperTools() throws {
        try withRuntime { runtime in
            let item = GuestInstallerItem(
                id: String(repeating: "a", count: 64), name: "Codex.tar.gz", version: "0.172.0", bytes: 42)
            let store = runtime.installationQueue
            try store.update {
                try $0.edit(.add(item), revision: $0.revision)
                try $0.edit(.pause(true), revision: $0.revision)
            }
            let before = try store.read()
            let job = try #require(before.jobs.first)
            #expect(throws: AgentVMError.self) {
                try runtime.checkInstallerStartup(automated: true, requirement: .normal)
            }
            try runtime.checkInstallerStartup(automated: false, requirement: .normal)
            #expect(try store.read() == before)
            try store.update { try $0.edit(.cancel(job.id), revision: $0.revision) }
            try runtime.checkInstallerStartup(automated: true, requirement: .normal)
            #expect(try store.read().paused)
        }
    }

    @Test(arguments: [GuestDeveloperTool.codex, .xcode])
    func savedSetupPreservesQueuedWorkInsteadOfReportingMissingMedia(_ tool: GuestDeveloperTool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = VMLibrary(root: root)
        try library.prepare()
        let media = root.appending(path: tool == .codex ? "codex-0.177.3.tar.gz" : "Xcode.xip")
        try Data([1, 2]).write(to: media)
        let selection = VMInstallerSelection(tools: [tool: media], additionalFiles: [])
        let plan = try VMSetupPlan(id: UUID(), installers: selection)
        var record = VMRecord(
            id: UUID(), name: "Setup Fixture", release: "27.3", build: "proof", diskGiB: 4, cpuCount: 4, memoryGiB: 8)
        record.setupPlan = plan
        let runtime = VMRuntime(library: library, record: record)
        try FileManager.default.createDirectory(at: runtime.directory, withIntermediateDirectories: false)
        let progress = VMSetupProgress(plan: plan, supportsGuest: record.supportsAgentVMGuest)
        try library.write(progress, to: runtime.directory.appending(path: VMSetupProgress.filename))
        let item = GuestInstallerItem(
            id: String(repeating: "a", count: 64), name: "Codex.tar.gz", version: "0.172.0", bytes: 42)
        let store = runtime.installationQueue
        try store.update {
            try $0.edit(.add(item), revision: $0.revision)
            try $0.edit(.pause(true), revision: $0.revision)
        }
        let before = try store.read()
        do {
            _ = try await runtime.stageSavedSetup(bootID: UUID(), requirement: .normal)
            Issue.record("Startup proceeded despite the pending installation.")
        } catch {
            #expect(error.localizedDescription.contains("Installation Queue"))
        }
        #expect(try store.read() == before)
        #expect(try runtime.setupHistory()?[.init(tool)]?.latest.reason != .savedMediaUnavailable)
        let claimed = try store.update {
            try $0.edit(.pause(false), revision: $0.revision)
            return $0.claim(boot: UUID(), session: .init(guestBoot: UUID(), user: 501, app: UUID()))
        }
        let job = try #require(claimed)
        let session = try #require(job.session)
        let attempt = try #require(job.attempt)
        try store.update {
            $0.record(.init(request: attempt, item: item.id, phase: .complete, version: item.version), session: session)
        }
        try runtime.checkInstallerStartup(automated: true, requirement: .normal)
    }

    @Test func defaultsNewOnlineToolsToTheOfficialSourceAndKeepsSavedLocalInstallers() {
        let pkg = URL(filePath: "/tmp/CLT.pkg")
        var draft = VMInstallerDraft(.init(tools: [.commandLineTools: pkg], additionalFiles: []))
        draft.selectedTools.formUnion([.homebrew, .codex])
        #expect(draft.isComplete)
        #expect(draft.selection.tools == [.commandLineTools: pkg])
        #expect(draft.selection.requestedOnlineTools == [.homebrew, .codex])
        draft.localTools.insert(.homebrew)
        #expect(!draft.isComplete)

        var fresh = VMInstallerDraft()
        fresh.selectedTools = [.commandLineTools]
        #expect(fresh.isComplete && fresh.selection.requestedOnlineTools == [.commandLineTools])
    }

    @Test func stagesOnlinePrerequisitesBeforeTheOfflineHomebrewPackage() throws {
        try withRuntime { runtime in
            let pkg = runtime.library.root.appending(path: "Homebrew.pkg")
            try Data([1]).write(to: pkg)
            let selection = VMInstallerSelection(
                tools: [.homebrew: pkg], additionalFiles: [], onlineTools: [.commandLineTools, .codex])
            let options = try VMSetupPlan(id: UUID(), installers: selection)
            var progress = VMSetupProgress(plan: options, supportsGuest: true)
            #expect(progress.installerBatch(from: selection, networkConnected: false).isEmpty)
            let first = progress.installerBatch(from: selection, networkConnected: true)
            #expect(first.tools.isEmpty && first.requestedOnlineTools == [.commandLineTools, .codex])
            let boot = UUID()
            let run = VMDeveloperToolsRun(runtime: runtime, id: boot)
            let identity = try run.prepare(first.tools, onlineTools: first.requestedOnlineTools)
            defer { try? run.removeMedia(matching: identity) }
            let job = try GuestDeveloperToolsJob.read(from: run.directory, id: boot).job
            #expect(job.needsNetwork && job.media.isEmpty && job.selectedTools == [.commandLineTools, .codex])
            progress.claim(first, bootID: boot)
            let results: [GuestDeveloperToolsReport.Result] = [
                .init(tool: .commandLineTools, version: "27.3"), .init(tool: .codex, version: "0.172.0"),
            ]
            progress.record(.init(jobID: boot, phase: .complete, results: results))
            let remaining = progress.installerBatch(from: selection, networkConnected: false)
            #expect(remaining.needsOfflineBoot && remaining.tools == [.homebrew: pkg] && !remaining.needsNetwork)
        }
    }

    @Test func stagesHomebrewAfterSelectedDeveloperToolsAndRetainsItsSetupStep() throws {
        try withRuntime { runtime in
            let folder = runtime.library.root
            let brew = folder.appending(path: "Homebrew.pkg")
            let clt = folder.appending(path: "CLT.dmg")
            let xcode = folder.appending(path: "Xcode.xip")
            for file in [brew, clt, xcode] { try Data([1]).write(to: file) }
            let input = VMInstallerSelection(
                tools: [.homebrew: brew, .xcode: xcode, .commandLineTools: clt], additionalFiles: [])
            #expect(throws: GuestDeveloperToolsError.self) { try GuestDeveloperTool.homebrew.installer(at: clt) }
            try input.validate(guestMajor: 27, sharedFolders: [])
            let id = UUID()
            let run = VMDeveloperToolsRun(runtime: runtime, id: id)
            let identity = try run.prepare(input.tools)
            let manifest = try GuestDeveloperToolsJob.read(from: run.directory, id: id).job
            #expect(manifest.includesHomebrew)
            #expect(manifest.media.map(\.fileName) == ["commandLineTools.dmg", "xcode.xip", "homebrew.pkg"])
            let plan = try VMSetupPlan(id: UUID(), installers: input)
            var progress = VMSetupProgress(plan: plan, supportsGuest: true)
            progress.claim(input, bootID: id)
            progress.record(.init(jobID: id, phase: .installing, currentTool: .homebrew))
            #expect(progress.steps[.homebrew]?.status == .installing)
            progress.record(.init(jobID: id, phase: .complete, results: [.init(tool: .homebrew, version: "7.0.17")]))
            #expect(progress.steps[.homebrew]?.status == .complete)
            #expect(progress.steps[.homebrew]?.version == "7.0.17")
            try run.removeMedia(matching: identity)
        }
    }

    @Test func stagesOnlyTheExplicitInstallerAndAttachesItReadOnly() throws {
        try withRuntime { runtime in
            let location = runtime.library.root.appending(path: "Example CLT.dmg")
            let contents = Data("owned installer fixture".utf8)
            try contents.write(to: location)
            let jobID = UUID()
            let run = VMDeveloperToolsRun(runtime: runtime, id: jobID)
            let identity = try run.prepare([.commandLineTools: location])
            let job = try GuestDeveloperToolsJob.read(from: run.directory, id: jobID).job
            let media = try #require(job.media.first)
            #expect(job.media.count == 1 && media.tool == .commandLineTools && media.bytes == contents.count)
            #expect(try Data(contentsOf: run.directory.appending(path: media.fileName)) == contents)
            let files = try Set(FileManager.default.contentsOfDirectory(atPath: run.directory.path))
            #expect(files == [GuestDeveloperToolsJob.filename, media.fileName])
            #expect(throws: GuestDeveloperToolsError.self) {
                _ = try GuestDeveloperToolsJob.read(from: run.directory, id: UUID())
            }

            let configuration = VZVirtualMachineConfiguration()
            try GuestSetupShare.attach(to: configuration, developerTools: run.directory)
            let first = configuration.directorySharingDevices.first
            let device = try #require(first as? VZVirtioFileSystemDeviceConfiguration)
            let share = try #require(device.share as? VZMultipleDirectoryShare)
            let installer = try #require(share.directories["AgentVM Installers"])
            #expect(installer.isReadOnly && installer.url == run.directory)
            try run.removeMedia(matching: identity)
            #expect(!FileManager.default.fileExists(atPath: run.directory.path))
            #expect(try Data(contentsOf: location) == contents)
        }
    }

    @Test func localCodexArchiveDoesNotNeedNetworkingOrAdministratorMedia() throws {
        try withRuntime { runtime in
            let folder = runtime.library.root
            let archive = folder.appending(path: GuestCodexReleaseArchive.filename)
            let wrongFormat = folder.appending(path: "codex.gz")
            for file in [archive, wrongFormat] { try Data([1]).write(to: file) }
            #expect(throws: GuestDeveloperToolsError.self) { try GuestDeveloperTool.codex.installer(at: wrongFormat) }
            let selection = VMInstallerSelection(tools: [.codex: archive], additionalFiles: [])
            try selection.validate(guestMajor: 27, sharedFolders: [])
            #expect(selection.needsNetwork == false)
            #expect(selection.needsOfflineBoot == false)

            let run = VMDeveloperToolsRun(runtime: runtime, id: UUID())
            let identity = try run.prepare(selection.tools)
            defer { try? run.removeMedia(matching: identity) }
            let job = try GuestDeveloperToolsJob.read(from: run.directory, id: run.id).job
            #expect(job.codexArchive?.fileName == "codex.tar.gz")
            #expect(job.administratorMedia.isEmpty)
            #expect(job.userTools == [.codex])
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
            let identity = try run.prepare([:], additionalFiles: [source])
            let manifest = try GuestDeveloperToolsJob.read(from: run.directory, id: run.id).job
            let additional = run.directory.appending(path: "Additional Files")
            #expect(manifest.media.isEmpty && manifest.hasAdditionalFiles == true)
            #expect(GuestDeveloperToolsJob.additionalFilesDirectory(in: run.directory)?.path == additional.path)
            #expect(!FileManager.default.fileExists(atPath: run.statusFile.path))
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
            let identity = try run.prepare([:], additionalFiles: [source])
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
            #expect(throws: AgentVMError.self) { try run.prepare([:], additionalFiles: [source]) }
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
        draft.selectedTools.insert(.xcode)
        #expect(!draft.isComplete)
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

    @Test func doesNotTreatAdditionalFilesAsAutomatedMedia() throws {
        try withRuntime { runtime in
            let automatic = runtime.library.root.appending(path: "CLT.dmg")
            let manual = runtime.library.root.appending(path: "commandLineTools.dmg")
            try Data("automatic fixture".utf8).write(to: automatic)
            try Data("manual fixture".utf8).write(to: manual)
            let run = VMDeveloperToolsRun(runtime: runtime, id: UUID())
            _ = try run.prepare([.commandLineTools: automatic], additionalFiles: [manual])
            let job = try GuestDeveloperToolsJob.read(from: run.directory, id: run.id).job
            #expect(job.media.map(\.tool) == [.commandLineTools] && job.hasAdditionalFiles == true)
            #expect(VMDeveloperToolsRun.readStatus(in: runtime)?.jobID == run.id)
            let staged = try #require(job.media.first)
            let source = try GuestInstallerFile(staged, in: run.directory)
            #expect(try Data(contentsOf: source.checkedURL()) == Data("automatic fixture".utf8))
        }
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
            try selection.validate(guestMajor: 15, sharedFolders: [])
            #expect(throws: AgentVMError.self) { try selection.validate(guestMajor: 14, sharedFolders: []) }
            let filesOnly = VMInstallerSelection(tools: [:], additionalFiles: [extra])
            try filesOnly.validate(guestMajor: 13, sharedFolders: [])
            #expect(throws: AgentVMError.self) { try filesOnly.validate(guestMajor: 12, sharedFolders: []) }
        }
    }

    @Test func rejectsAReplacedInstallerPathAfterDigestVerification() throws {
        try withRuntime { runtime in
            let original = runtime.library.root.appending(path: "CLT.dmg")
            let bytes = Data("original installer".utf8)
            try bytes.write(to: original)
            let run = VMDeveloperToolsRun(runtime: runtime, id: UUID())
            _ = try run.prepare([.commandLineTools: original])
            let job = try GuestDeveloperToolsJob.read(from: run.directory, id: run.id).job
            let media = try #require(job.media.first)
            let verified = try GuestInstallerFile(media, in: run.directory)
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
            #expect(throws: AgentVMError.self) { try run.prepare([:], additionalFiles: [first, second]) }
            #expect(throws: AgentVMError.self) { try run.prepare([:], additionalFiles: [alias]) }
            #expect(throws: AgentVMError.self) { try run.prepare([:], additionalFiles: [secondFolder]) }
            #expect(throws: AgentVMError.self) { try run.prepare([:], additionalFiles: [aliasedAncestor]) }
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

    @Test func rejectsWrongInstallerFormatsAndCleansPartialStaging() throws {
        try withRuntime { runtime in
            let package = runtime.library.root.appending(path: "Example.pkg")
            try Data("fixture".utf8).write(to: package)
            let run = VMDeveloperToolsRun(runtime: runtime, id: UUID())
            #expect(throws: GuestDeveloperToolsError.self) { try run.prepare([.xcode: package]) }
            #expect(!FileManager.default.fileExists(atPath: run.directory.path))
            #expect(FileManager.default.fileExists(atPath: package.path))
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

    @Test func anOrdinaryRestartDoesNotResumeAnInterruptedInstallStatus() throws {
        try withRuntime { runtime in
            let previous = UUID()
            try VMDeveloperToolsRun(runtime: runtime, id: previous).write(.init(jobID: previous, phase: .installing))
            let ordinary = UUID()
            let session = runtime.session(ordinary)
            try FileManager.default.createDirectory(at: session, withIntermediateDirectories: false)
            let runner = try VMFileLock(at: runtime.lock)
            let sessionLock = try VMFileLock(at: session.appending(path: "session.lock"))
            defer {
                sessionLock.release()
                runner.release()
            }
            try runtime.library.write(VMBoot(id: ordinary, networkConnected: false), to: runtime.statusFile)
            #expect(runtime.status()?.id == ordinary)
            #expect(VMDeveloperToolsRun.readStatus(in: runtime)?.phase == .interrupted)
        }
    }

    @Test func refusesToRemoveAReplacementMediaDirectory() throws {
        try withRuntime { runtime in
            let image = runtime.library.root.appending(path: "Example.dmg")
            try Data("fixture".utf8).write(to: image)
            let run = VMDeveloperToolsRun(runtime: runtime, id: UUID())
            let identity = try run.prepare([.commandLineTools: image])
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
