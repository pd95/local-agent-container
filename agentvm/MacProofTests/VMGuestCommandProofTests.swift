import AppKit
import Darwin
import Foundation
import SwiftUI
import Testing
import UserNotifications

@testable import AgentVM

@MainActor
struct VMGuestCommandProofTests {
    private let name = "AgentVM Proof — Console-Free"

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "console-free"))
    func preparesOfflineGuestUpdateProof() async throws {
        try await prepareClones(workspace: .guestUpdate, title: "Guest Update")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "console-free"))
    func updatesConnectedGuestForInstaller() async throws {
        try await verifyConnectedUpdate(changed: false)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "console-free"))
    func updatesConnectedGuestAfterSourceChange() async throws {
        try await verifyConnectedUpdate(changed: true)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "console-free"))
    func approvesMatchingInstallerBuildInManager() async throws {
        try await verifyConnectedUpdate(changed: false, manual: true)
    }

    private func verifyConnectedUpdate(changed: Bool, manual: Bool = false) async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let work = try seed.openOwnedWorkspace(.guestUpdate)
        let checkpoint = try #require(try work.reservation())
        let records = try work.library.records()
        let bases = try VMBaseStore(library: work.library).revisions()
        try #require(records.count == 3 && bases.count == 1)
        let suffix = changed ? "Enabled" : "Disabled"
        let record = try #require(records.first { $0.name == "AgentVM Proof — Guest Update " + suffix })
        try #require(record.baseRevisionID == bases.first?.id && record.automaticGuestUpdates != false)
        let vm = VMRuntime(library: work.library, record: record)
        do {
            if !changed && !manual {
                try await checkQuietConnectedStart(vm)
                try await checkOptedOutInstallation(vm)
            }
            let schedule = VMRuntime.ScheduledInstallation(
                edit: .installOnline(.codex), revision: try vm.installationQueue.read().revision,
                shutDownWhenFinished: true)
            let boot = try await vm.start(
                showConsole: false, offline: false, guestCommands: false, skipGuestUpdate: manual, scheduled: schedule)
            let deadline = ContinuousClock.now + .seconds(90)
            var original: GuestBuild.Report?
            var approved = false
            while .now < deadline {
                let current = try #require(vm.status())
                try #require(current.id == boot.id && current.networkConnected && current.consoleVisible == false)
                try #require(current.guestCommandSocket == nil && current.guestCommandReadiness == nil)
                if let failure = current.startupUpdateFailure { throw AgentVMError(failure) }
                if let report = current.liveGuestBuild(), let offered = report.offered {
                    if current.guestUpdate == .updated {
                        let prior = try #require(original)
                        try #require(report.matchesInstallerBuild && report.session.app != prior.session.app)
                        try #require(report.session.guestBoot == prior.session.guestBoot)
                        try #require(report.session.user == prior.session.user && prior.offered == offered)
                        break
                    }
                    if !report.matchesInstallerBuild {
                        try #require(report.installed.needsUpdate(from: offered) == changed)
                        try #require((report.installed.fingerprint == offered.fingerprint) != changed)
                        original = report
                        try #require(try vm.installationQueue.read().jobs.last?.attempt == nil)
                        if manual && !approved && current.canUpdateGuest {
                            let job = try #require(try vm.installationQueue.read().jobs.last)
                            try #require(current.pendingInstallerJob == job.id && job.state == .waiting)
                            try #require(current.guestGuidance?.contains("Update Guest") == true)
                            try await vm.approveGuestUpdate(current)
                            approved = true
                        }
                    }
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            try #require(vm.status()?.guestUpdate == .updated)
            try #require(approved == manual)
            let queue = try await waitForQueue(vm, boot: boot) { $0.jobs.last?.state == .verified }
            try #require(queue.jobs.last?.observedVersion != nil && queue.jobs.last?.boot == boot.id)
            try await vm.waitForCleanShutdown(bootID: boot.id)
            if changed || manual {
                try work.removeCloneWorkspace(
                    matching: checkpoint, records: records, revisions: bases, workspace: .guestUpdate)
            }
        } catch {
            try await retireUnavailableGuest(vm)
            throw error
        }
    }

    private func checkQuietConnectedStart(_ vm: VMRuntime) async throws {
        let boot = try await vm.start(showConsole: false, offline: false, guestCommands: false)
        let deadline = ContinuousClock.now + .seconds(90)
        while .now < deadline {
            let current = try #require(vm.status())
            try #require(current.id == boot.id && current.networkConnected && current.guestUpdate == nil)
            if let report = current.liveGuestBuild(), let offered = report.offered {
                try #require(!report.matchesInstallerBuild && !report.installed.needsUpdate(from: offered))
                try #require(!current.canUpdateGuest && current.guestCommandSocket == nil)
                try vm.request(.stop, boot: boot)
                try await vm.waitForCleanShutdown(bootID: boot.id)
                return
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw AgentVMError("No signed Guest comparison on connected startup.")
    }

    private func checkOptedOutInstallation(_ vm: VMRuntime) async throws {
        let schedule = VMRuntime.ScheduledInstallation(
            edit: .installOnline(.codex), revision: try vm.installationQueue.read().revision,
            shutDownWhenFinished: true)
        let boot = try await vm.start(
            showConsole: false, offline: false, guestCommands: false, skipGuestUpdate: true, scheduled: schedule)
        let deadline = ContinuousClock.now + .seconds(90)
        while .now < deadline {
            let current = try #require(vm.status())
            try #require(current.id == boot.id && current.networkConnected && current.guestUpdate == nil)
            let queue = try vm.installationQueue.read()
            let job = try #require(queue.jobs.first)
            try #require(job.state == .waiting && job.attempt == nil && current.guestCommandSocket == nil)
            if current.canUpdateGuest, current.packageAttention?[job.id] != nil {
                try #require(current.pendingInstallerJob == job.id)
                try #require(current.guestGuidance?.contains("Update Guest") == true)
                try vm.request(.stop, boot: boot)
                try await vm.waitForCleanShutdown(bootID: boot.id)
                try vm.editStoppedQueue(.cancel(job.id), revision: vm.installationQueue.read().revision)
                return
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw AgentVMError("The opted-out installation did not show a matching-build requirement.")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "console-free"))
    func preparesOfflineInstallerProof() async throws {
        try await prepareClones(workspace: .installerLibrary, title: "Installer Library")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "console-free"))
    func verifiesConnectedShutdownAndOfflineQueueIsolation() async throws {
        try await preparesOfflineInstallerProof()
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let work = try seed.openOwnedWorkspace(.installerLibrary)
        let records = try work.library.records()
        let bases = try VMBaseStore(library: work.library).revisions()
        let checkpoint = try #require(try work.reservation())
        try #require(records.count == 3 && bases.count == 1)
        let vms = try ["Disabled", "Enabled"].map { suffix in
            let record = try #require(records.first { $0.name == "AgentVM Proof — Installer Library " + suffix })
            try #require(record.baseRevisionID == bases.first?.id)
            return VMRuntime(library: work.library, record: record)
        }
        let offline = vms[0]
        let connected = vms[1]
        let catalog = VMInstallerLibrary(library: work.library)
        let archive = checkout.appending(path: "agentvm/inputs/installers/codex-package-aarch64-apple-darwin.tar.gz")
        let item = try await Task.detached { try catalog.importInstaller(archive, tool: .codex) }.value
        do {
            let revision = try offline.installationQueue.read().revision
            try offline.editStoppedQueue(.installOnline(.commandLineTools), revision: revision)
            try offline.editStoppedQueue(.install(item), revision: offline.installationQueue.read().revision)
            let note = work.library.root.appending(path: "proof-note.txt")
            try Data("Additional Files proof".utf8).write(to: note, options: .withoutOverwriting)
            let files = VMInstallerSelection(tools: [:], additionalFiles: [note])
            let first = try await offline.start(
                showConsole: false, offline: true, installers: files, guestCommands: false)
            try #require(first.installerShare == .attached && first.additionalInstallerFiles == true)
            let run = VMDeveloperToolsRun(runtime: offline, id: first.id)
            let folder = try #require(GuestDeveloperToolsJob.additionalFilesDirectory(in: run.directory))
            try #require(try Data(contentsOf: folder.appending(path: note.lastPathComponent)) == Data(contentsOf: note))
            let result = try await waitForQueue(offline, boot: first) { $0.jobs.last?.state == .verified }
            try #require(result.jobs.map(\.state) == [.waiting, .verified])
            try #require(result.jobs.first?.attempt == nil && result.jobs.last?.observedVersion == item.version)
            try #require(try connected.installationQueue.read().jobs.isEmpty)
            let schedule = VMRuntime.ScheduledInstallation(
                edit: .installOnline(.codex), revision: try connected.installationQueue.read().revision,
                shutDownWhenFinished: true)
            let second = try await connected.start(
                showConsole: false, offline: false, guestCommands: false, scheduled: schedule)
            try #require(second.networkConnected && second.guestCommandSocket == nil)
            _ = try await waitForQueue(connected, boot: second) { $0.jobs.first?.state == .verified }
            try await connected.waitForCleanShutdown(bootID: second.id)
            let finished = try connected.installationQueue.read()
            try #require(finished.jobs.count == 1 && finished.jobs.first?.state == .verified)
            try #require(finished.jobs.first?.onlineTool == .codex && finished.jobs.first?.observedVersion != nil)
            try #require(finished.shutdown == nil && connected.hasCleanShutdown(bootID: second.id))
            try #require(offline.status()?.id == first.id && offline.status()?.networkConnected == false)
            try #require(try offline.installationQueue.read().jobs.first?.state == .waiting)
            try offline.request(.stop, boot: first)
            try await offline.waitForCleanShutdown(bootID: first.id)
            try #require(!FileManager.default.fileExists(atPath: run.directory.path))
            try work.removeCloneWorkspace(
                matching: checkpoint, records: records, revisions: bases, workspace: .installerLibrary)
        } catch {
            for vm in vms { try await retireUnavailableGuest(vm) }
            try work.removeCloneWorkspace(
                matching: checkpoint, records: records, revisions: bases, workspace: .installerLibrary)
            throw error
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "console-free"))
    func checksOfflinePackageRequestsAcrossGuestRestart() async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let work = try seed.openOwnedWorkspace(.installerLibrary)
        let records = try work.library.records()
        let bases = try VMBaseStore(library: work.library).revisions()
        let checkpoint = try #require(try work.reservation())
        try #require(records.count == 3 && bases.count == 1)
        let vms = try ["Disabled", "Enabled"].map { suffix in
            let record = try #require(records.first { $0.name == "AgentVM Proof — Installer Library " + suffix })
            try #require(record.baseRevisionID == bases.first?.id)
            return VMRuntime(library: work.library, record: record)
        }
        do {
            let vm = vms[0]
            let other = vms[1]
            let boot = try await startOfflineQueue(vm)
            let isolated = try await startOfflineQueue(other)
            let current = try await readyForQueue(vm, boot: boot)
            try #require(current.liveGuestBuild()?.supportsPackages == true)
            let queue = vm.installationQueue
            let python = GuestPackageRequest(ecosystem: .python, name: "demo", environment: "missing")
            let formula = GuestPackageRequest(ecosystem: .homebrew, name: "jq")
            let entries: [GuestHomebrewSearch.Entry] = [
                .init(kind: .formula, name: "jq", version: nil, summary: "JSON"),
                .init(kind: .cask, name: "chatgpt", version: nil, summary: "ChatGPT"),
            ]
            try VMHomebrewCatalog(library: work.library).publish(.init(updated: Date(), entries: entries))
            try await vm.editQueue(.addPackage(python), revision: queue.read().revision, boot: current)
            try await vm.editQueue(.addPackage(formula), revision: queue.read().revision, boot: current)
            let failed = try await waitForQueue(vm, boot: current, expectedFailure: true) {
                $0.jobs.count == 2 && $0.jobs.first?.state == .failed && $0.jobs.last?.packageProblem != nil
            }
            let first = try #require(failed.jobs.first)
            try #require(first.packageProblem == .environmentMissing)
            let last = try #require(failed.jobs.last)
            try #require(last.packageProblem == .homebrewMissing || last.packageProblem == .network)
            try #require(last.state == (last.packageProblem == .network ? .waiting : .failed))
            let notices: Set<UUID> = last.state == .waiting ? [first.id] : [first.id, last.id]
            try #require(try other.installationQueue.read().jobs.isEmpty)
            try #require(other.status()?.id == isolated.id && other.status()?.packageAttention?.isEmpty == true)
            _ = try await packageInventory(vm, attention: notices)
            let previous = try #require(GuestSoftwareInventory.read(from: vm.directory)?.packageDate)
            try vm.request(.stop, boot: current)
            try await vm.waitForCleanShutdown(bootID: current.id)
            let restarted = try await startOfflineQueue(vm)
            try #require(try queue.read() == failed)
            try await vm.editQueue(.retry(first.id), revision: failed.revision, boot: restarted)
            let retried = try await waitForQueue(vm, boot: restarted, expectedFailure: true) {
                $0.jobs.first?.state == .failed && $0.jobs.first?.attempt != first.attempt
            }
            try #require(retried.jobs.first?.packageProblem == .environmentMissing)
            try #require(retried.jobs.last == last)
            let inventory = try await packageInventory(vm, attention: notices, after: previous)
            try #require(inventory.environments.isEmpty)
            try #require(inventory.homebrew == (last.packageProblem == .network))
            for job in retried.jobs {
                let action: GuestInstallationQueue.Edit = job.state == .waiting ? .cancel(job.id) : .discard(job.id)
                try await vm.editQueue(action, revision: queue.read().revision, boot: restarted)
            }
            _ = try await packageInventory(vm, attention: [])
            try #require(try queue.read().visibleJobs.allSatisfy { $0.state == .canceled })
            try await vm.editQueue(.clearCompleted, revision: queue.read().revision, boot: restarted)
            try #require(try queue.read().visibleJobs.isEmpty)
            for runtime in vms {
                let live = try #require(runtime.status())
                try runtime.request(.stop, boot: live)
                try await runtime.waitForCleanShutdown(bootID: live.id)
            }
            try work.removeCloneWorkspace(
                matching: checkpoint, records: records, revisions: bases, workspace: .installerLibrary)
        } catch {
            for runtime in vms { try await retireUnavailableGuest(runtime) }
            throw error
        }
    }

    private func packageInventory(
        _ vm: VMRuntime, attention: Set<UUID>, after: Date = .distantPast
    ) async throws -> GuestPackageTools.Snapshot {
        let deadline = ContinuousClock.now + .seconds(30)
        while .now < deadline {
            if let live = vm.status(), let notices = live.packageAttention, Set(notices.keys) == attention,
                let report = GuestSoftwareInventory.read(from: vm.directory), let date = report.packageDate,
                date > after, let inventory = report.packages
            {
                return inventory
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw AgentVMError("Guest did not publish package inventory and attention.")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "console-free"))
    func downloadsFromOfflineGuestAndReusesThePackageInAnotherRunner() async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let work = try seed.openOwnedWorkspace(.installerLibrary)
        let records = try work.library.records()
        let bases = try VMBaseStore(library: work.library).revisions()
        let checkpoint = try #require(try work.reservation())
        try #require(records.count == 3 && bases.count == 1)
        let vms = try ["Disabled", "Enabled"].map { suffix in
            let record = try #require(records.first { $0.name == "AgentVM Proof — Installer Library " + suffix })
            try #require(record.baseRevisionID == bases.first?.id)
            return VMRuntime(library: work.library, record: record)
        }
        let library = work.library
        let store = VMInstallerLibrary(library: library)
        try #require(try store.catalog().isEmpty)
        let installers = checkout.appending(path: "agentvm/.agentvm/installers")
        let archive = installers.appending(path: "codex-package-aarch64-apple-darwin-0.172.0.tar.gz")
        let file = library.root.appending(path: GuestCodexReleaseArchive.filename)
        try FileManager.default.copyItem(at: archive, to: file)
        let (handle, bytes) = try GuestDeveloperToolsJob.openFile(file)
        defer { try? handle.close() }
        let digest = try GuestDeveloperToolsJob.digest(of: handle, bytes: bytes)
        let offer = GuestCodexOffer(version: "0.172.0", bytes: bytes, digest: digest)
        try library.write(offer, to: library.root.appending(path: ".codex-download-proof"))
        do {
            let first = try await startOfflineQueue(vms[0])
            let second = try await startOfflineQueue(vms[1])
            try vms[0].request(.console, boot: first)
            let deadline = ContinuousClock.now + .seconds(210)
            while .now < deadline, try vms[0].installationQueue.read().jobs.first?.state != .verified {
                try #require(vms[1].status()?.installer == nil && vms[1].status()?.consoleVisible == false)
                try await Task.sleep(for: .milliseconds(250))
            }
            let firstJob = try #require(try vms[0].installationQueue.read().jobs.first)
            try #require(firstJob.state == .verified && firstJob.offer == offer)
            try #require(firstJob.observedVersion == offer.version)
            let item = try #require(try store.catalog().first)
            try #require(store.managedOffer(for: item) == offer && firstJob.media == item)
            let current = try await readyForQueue(vms[1], boot: second)
            let edit = GuestInstallationQueue.Edit.downloadCodex(offer, latest: false)
            try await vms[1].editQueue(edit, revision: vms[1].installationQueue.read().revision, boot: current)
            let reused = try await waitForQueue(vms[1], boot: second) { $0.jobs.first?.state == .verified }
            try #require(reused.jobs.first?.media == item && reused.jobs.first?.observedVersion == offer.version)
            let markers = try FileManager.default.contentsOfDirectory(atPath: library.root.path)
            try #require(markers.filter { $0.hasPrefix("download-") }.count == 1)
            for (vm, boot) in zip(vms, [first, second]) {
                try #require(vm.status()?.guestCommandSocket == nil && vm.status()?.networkConnected == false)
                try vm.request(.stop, boot: boot)
                try await vm.waitForCleanShutdown(bootID: boot.id)
            }
            try work.removeCloneWorkspace(
                matching: checkpoint, records: records, revisions: bases, workspace: .installerLibrary)
        } catch {
            for vm in vms { try await retireUnavailableGuest(vm) }
            throw error
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "console-free"))
    func verifiesNativeAttentionAcrossRunnerLoss() async throws {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        try #require(settings.authorizationStatus == .authorized && settings.notificationCenterSetting == .enabled)
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let work = try seed.openOwnedWorkspace(.installerLibrary)
        let records = try work.library.records()
        let bases = try VMBaseStore(library: work.library).revisions()
        let checkpoint = try #require(try work.reservation())
        try #require(records.count == 3 && bases.count == 1)
        let vms = try ["Enabled", "Disabled"].map { suffix in
            let record = try #require(records.first { $0.name == "AgentVM Proof — Installer Library " + suffix })
            try #require(record.baseRevisionID == bases.first?.id && !record.connectsNetworkOnStart)
            return VMRuntime(library: work.library, record: record)
        }
        let items = try makeProofApplications(in: VMInstallerLibrary(library: work.library), multipleApps: true)
        let item = try #require(items.first)
        try #require(setenv("AGENTVM_PROOF_NOTIFICATIONS", "1", 1) == 0)
        defer { unsetenv("AGENTVM_PROOF_NOTIFICATIONS") }
        let first = vms[0]
        let other = vms[1]
        do {
            let firstID = UUID()
            let runner = try first.spawn(bootID: firstID, showConsole: false, offline: true)
            let started = try await first.waitForBoot(runner, id: firstID)
            let boot = try await readyForQueue(first, boot: started)
            let sibling = try await startOfflineQueue(other)
            try await first.install(item, boot: boot)
            try await other.install(item, boot: sibling)
            let old = try await nativeInstallerAlert(first, boot: boot)
            let independent = try await nativeInstallerAlert(other, boot: sibling)
            try await checkNativeAlerts([old, independent], absent: [])
            try #require(first.status()?.id == boot.id && runner.isRunning)
            // Only this disposable child loses its runner. Its installation is waiting for a choice.
            runner.terminate()
            let deadline = ContinuousClock.now + .seconds(15)
            while runner.isRunning, .now < deadline { try await Task.sleep(for: .milliseconds(200)) }
            try #require(!runner.isRunning && !VMFileLock.isHeld(at: first.lock))
            try #require(!first.hasCleanShutdown(bootID: boot.id))
            try await checkNativeAlerts([old, independent], absent: [])
            let next = try await startOfflineQueue(first)
            try #require(next.id != boot.id)
            try await checkNativeAlerts([independent], absent: [old])
            try first.openAttention(old.id.notificationID)
            try #require(first.status()?.consoleVisible == false && other.status()?.consoleVisible == false)
            try first.request(.stop, boot: next)
            try await first.waitForCleanShutdown(bootID: next.id)
            try await checkNativeAlerts([independent], absent: [old])
            try other.openAttention(independent.id.notificationID)
            let cancel = ContinuousClock.now + .seconds(75)
            while .now < cancel, other.status()?.installer?.busy == true {
                try await Task.sleep(for: .milliseconds(250))
            }
            try #require(other.status()?.installer?.busy != true, "Cancel the chooser in the Disabled proof VM.")
            try other.request(.stop, boot: sibling)
            try await other.waitForCleanShutdown(bootID: sibling.id)
            try await checkNativeAlerts([], absent: [old, independent])
            try work.removeCloneWorkspace(
                matching: checkpoint, records: records, revisions: bases, workspace: .installerLibrary)
        } catch {
            for vm in vms where vm.status()?.installer?.busy != true { try? await retireUnavailableGuest(vm) }
            throw error
        }
    }

    private func nativeInstallerAlert(_ vm: VMRuntime, boot: VMBoot) async throws -> VMAttentionAlert {
        let deadline = ContinuousClock.now + .seconds(75)
        while .now < deadline {
            let current = try #require(vm.status())
            try #require(current.id == boot.id && current.consoleVisible == false && current.guestCommandSocket == nil)
            if let request = current.attention(for: vm.record.id).first(where: { $0.id.reason == .installation }) {
                return VMAttentionAlert(id: request.id, library: vm.library)
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw AgentVMError("The installer did not request a choice in \(vm.record.name).")
    }

    private func checkNativeAlerts(_ expected: [VMAttentionAlert], absent: [VMAttentionAlert]) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while .now < deadline {
            let delivered = await UNUserNotificationCenter.current().deliveredNotifications().map(\.request.identifier)
            if expected.allSatisfy({ alert in delivered.filter { $0 == alert.identifier }.count == 1 }),
                absent.allSatisfy({ !delivered.contains($0.identifier) })
            {
                return
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw AgentVMError("The proof notifications did not match the expected live and retired requests.")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "console-free"))
    func routesClosedConsoleInstallationApproval() async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let work = try seed.openOwnedWorkspace(.installerLibrary)
        let records = try work.library.records()
        let bases = try VMBaseStore(library: work.library).revisions()
        let checkpoint = try #require(try work.reservation())
        try #require(records.count == 3 && bases.count == 1)
        let vms = try ["Disabled", "Enabled"].map { suffix in
            let record = try #require(records.first { $0.name == "AgentVM Proof — Installer Library " + suffix })
            try #require(record.baseRevisionID == bases.first?.id)
            return VMRuntime(library: work.library, record: record)
        }
        let vm = vms[0]
        let other = vms[1]
        let items = try makeProofApplications(in: VMInstallerLibrary(library: work.library), multipleApps: true)
        let zip = try #require(items.first { $0.kind == .zip })
        let model = ManagerModel(library: work.library)
        model.reload()
        model.selection = vm.record.id
        let window = NSWindow(contentViewController: NSHostingController(rootView: ManagerView(model: model)))
        window.title = "AgentVM — Inventory Proof"
        window.setContentSize(.init(width: 940, height: 770))
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        defer { window.close() }
        do {
            let boot = try await startOfflineQueue(vm)
            let second = try await startOfflineQueue(other)
            let first = try await readyForQueue(vm, boot: boot)
            try await vm.install(zip, boot: first)
            let request = try await holdClosedChooser(vm, boot: first, model: model)
            try #require(other.status()?.attention(for: other.record.id).isEmpty == true)
            let sibling = try await readyForQueue(other, boot: second)
            try await other.install(zip, boot: sibling)
            let otherRequest = try await holdClosedChooser(other, boot: sibling, model: model)
            try #require(vm.status()?.attention(for: vm.record.id) == [request])
            try other.openAttention(request.id.notificationID)
            try vm.openAttention(request.id.notificationID)
            let until = ContinuousClock.now + .seconds(140)
            while .now < until, vm.status()?.installer?.busy == true {
                try #require(other.status()?.consoleVisible == false)
                try #require(other.status()?.attention(for: other.record.id) == [otherRequest])
                try await Task.sleep(for: .milliseconds(250))
            }
            let resolved = try #require(vm.status())
            try #require(resolved.installer?.phase == .failed && resolved.attention(for: vm.record.id).isEmpty)
            try #require(resolved.consoleVisible == true && resolved.id == boot.id)
            try vm.openAttention(request.id.notificationID)
            try #require(!FileManager.default.fileExists(atPath: vm.attentionFile(request.id).path))
            try #require(try vm.installationQueue.read().jobs.first?.state == .interrupted)
            try #require(other.status()?.attention(for: other.record.id) == [otherRequest])
            try await waitForChooserSelection(other, boot: second, request: otherRequest)
            for (runtime, current) in [(vm, boot), (other, second)] {
                try runtime.request(.stop, boot: current)
                try await runtime.waitForCleanShutdown(bootID: current.id)
            }
            try work.removeCloneWorkspace(
                matching: checkpoint, records: records, revisions: bases, workspace: .installerLibrary)
        } catch {
            for runtime in vms { try await retireUnavailableGuest(runtime) }
            throw error
        }
    }

    private func holdClosedChooser(_ vm: VMRuntime, boot: VMBoot, model: ManagerModel) async throws -> VMAttention {
        let deadline = ContinuousClock.now + .seconds(75)
        while .now < deadline, vm.status()?.installer?.phase != .attention {
            try await Task.sleep(for: .milliseconds(250))
        }
        let current = try #require(vm.status())
        let request = try #require(current.attention(for: vm.record.id).first)
        try #require(request.actionable && request.id.reason == .installation && request.id.boot == boot.id)
        let start = try #require(current.lastGuestContact)
        let until = ContinuousClock.now + .seconds(13)
        while .now < until {
            let state = try #require(vm.status())
            try #require(state.id == boot.id && state.guestIsConnected())
            try #require(state.consoleVisible == false && state.guestCommandSocket == nil)
            try #require(state.attention(for: vm.record.id) == [request])
            try await Task.sleep(for: .milliseconds(250))
        }
        let heartbeat = try #require(vm.status()?.lastGuestContact)
        try #require(heartbeat - start > GuestStatusWire.leaseDuration)
        let visible = try #require(model.boots[vm.record.id])
        try #require(visible.guestIsConnected() && visible.attention(for: vm.record.id) == [request])
        return request
    }

    private func waitForChooserSelection(_ vm: VMRuntime, boot: VMBoot, request: VMAttention) async throws {
        try vm.openAttention(request.id.notificationID)
        let deadline = ContinuousClock.now + .seconds(75)
        while .now < deadline {
            let state = try #require(vm.status())
            try #require(state.id == boot.id && state.guestIsConnected())
            if state.installer?.phase == .complete,
                let inventory = GuestSoftwareInventory.read(from: vm.directory),
                inventory.entries.contains(where: { $0.name == "Second" && $0.version == "1.0.0" })
            {
                let jobs = try vm.installationQueue.read().jobs
                try #require(jobs.count == 1 && jobs.first?.state == .verified)
                try #require(state.attention(for: vm.record.id).isEmpty)
                try vm.openAttention(request.id.notificationID)
                try #require(!FileManager.default.fileExists(atPath: vm.attentionFile(request.id).path))
                return
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw AgentVMError("The selected proof application was not verified in the second VM.")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "console-free"))
    func schedulesOfflineInstallationAndStopsOnlyItsOwnBoot() async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let work = try seed.openOwnedWorkspace(.installerLibrary)
        let records = try work.library.records()
        let bases = try VMBaseStore(library: work.library).revisions()
        let checkpoint = try #require(try work.reservation())
        try #require(records.count == 3 && bases.count == 1)
        let base = try #require(bases.first)
        let vms = try ["Disabled", "Enabled"].map { suffix in
            let record = try #require(records.first { $0.name == "AgentVM Proof — Installer Library " + suffix })
            try #require(record.baseRevisionID == base.id)
            return VMRuntime(library: work.library, record: record)
        }
        let vm = vms[0]
        let other = vms[1]
        let store = VMInstallerLibrary(library: work.library)
        let installers = checkout.appending(path: "agentvm/.agentvm/installers")
        let items = try await Task.detached {
            try ["0.172.0", "0.177.3"].map { version in
                if let item = try store.catalog().first(where: { $0.version == version }) { return item }
                let archive = installers.appending(path: "codex-package-aarch64-apple-darwin-\(version).tar.gz")
                return try store.importInstaller(archive)
            }
        }.value
        do {
            let previous = try other.installationQueue.read()
            if previous.jobs.map(\.state) == [.canceled, .verified] {
                let latest = try vm.installationQueue.read()
                let started = try #require(latest.jobs.first?.boot)
                let ordinary = try #require(previous.jobs.last?.boot)
                try #require(vm.hasCleanShutdown(bootID: started) && other.hasCleanShutdown(bootID: ordinary))
                try #require(latest.jobs.map(\.state) == [.verified])
                try #require(latest.jobs.first?.media == items[1] && latest.shutdown == nil)
                try #require(latest.jobs.first?.observedVersion == items[1].version)
                try #require(previous.jobs.first?.media == items[1] && previous.jobs.last?.media == items[0])
                try #require(previous.jobs.last?.observedVersion == items[0].version)
                try await verifyQueueCloneIsolation(other, item: items[1], work: work, checkpoint: checkpoint)
                return
            }
            try other.editStoppedQueue(.add(items[0]), revision: other.installationQueue.read().revision)
            let before = try other.installationQueue.read()
            try other.editStoppedQueue(.add(items[1]), revision: before.revision)
            let pending = try other.installationQueue.read()
            let extra = try #require(pending.waiting.last)
            try other.editStoppedQueue(.move(extra.id, earlier: true), revision: pending.revision)
            let moved = try other.installationQueue.read()
            try #require(moved.waiting.first?.id == extra.id)
            try other.editStoppedQueue(.cancel(extra.id), revision: moved.revision)
            let stopped = try other.installationQueue.read()
            try #require(stopped.waiting.map(\.media) == [items[0]])
            let scheduled = VMRuntime.ScheduledInstallation(
                edit: .latestCodex(), revision: try vm.installationQueue.read().revision, shutDownWhenFinished: true)
            let started = try await vm.start(
                showConsole: false, offline: true, guestCommands: false, scheduled: scheduled)
            let ordinary = try await startOfflineQueue(other)
            let exact = try await waitForQueue(other, boot: ordinary) { $0.jobs.last?.state == .verified }
            try #require(exact.jobs.first?.id == extra.id && exact.jobs.first?.state == .canceled)
            try #require(exact.jobs.last?.id == before.jobs.first?.id && exact.jobs.last?.media == items[0])
            try #require(exact.jobs.last?.observedVersion == "0.172.0")
            try #require(throws: AgentVMError.self) {
                try other.editStoppedQueue(.pause(true), revision: stopped.revision)
            }
            try await vm.waitForCleanShutdown(bootID: started.id, timeout: .seconds(120))
            let finished = try vm.installationQueue.read()
            try #require(finished.jobs.map(\.state) == [.verified])
            try #require(finished.jobs.first?.observedVersion == "0.177.3")
            try #require(finished.jobs.first?.media == items[1] && finished.shutdown == nil)
            try #require(other.status()?.id == ordinary.id && other.status()?.shutdown == nil)
            try other.request(.stop, boot: ordinary)
            try await other.waitForCleanShutdown(bootID: ordinary.id)
            try await verifyQueueCloneIsolation(other, item: items[1], work: work, checkpoint: checkpoint)
        } catch {
            for runtime in vms { try await retireUnavailableGuest(runtime) }
            throw error
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "console-free"))
    func publishesQueuedRefreshAsRevision() async throws {
        try await publishQueuedRefresh(fork: false)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "console-free"))
    func publishesQueuedRefreshAsNewBase() async throws {
        try await publishQueuedRefresh(fork: true)
    }

    private func publishQueuedRefresh(fork: Bool) async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let work = try seed.openOwnedWorkspace(.installerLibrary)
        let checkpoint = try #require(try work.reservation())
        let library = work.library
        let store = VMBaseStore(library: library)
        let clones = VMCloneStore(library: library)
        var records = try library.records()
        var bases = try store.revisions()
        try #require((records.count == 3 && bases.count == 1) || (fork && records.count == 5 && bases.count == 2))
        let base = try #require(try store.currentRevisions().first)
        let archive = checkout.appending(path: "agentvm/inputs/installers/codex-package-aarch64-apple-darwin.tar.gz")
        let item = try await Task.detached {
            try VMInstallerLibrary(library: library).importInstaller(archive, tool: .codex)
        }.value
        let draft = try await clones.createRefresh(from: base, networkOnStart: false)
        records.append(draft)
        let runtime = VMRuntime(library: library, record: draft)
        do {
            try runtime.editStoppedQueue(.install(item), revision: runtime.installationQueue.read().revision)
            let boot = try await startOfflineQueue(runtime)
            let installed = try await waitForQueue(runtime, boot: boot) { $0.jobs.first?.state == .verified }
            try #require(installed.jobs.first?.observedVersion == item.version)
            let first = try await waitForRefresh(runtime, boot: boot, restarted: false)
            let second: VMBoot
            if fork {
                try runtime.request(.console, boot: boot)
                second = boot
            } else {
                try runtime.request(.stop, boot: boot)
                try await runtime.waitForCleanShutdown(bootID: boot.id)
                try #require(!runtime.refreshIsReadyToSave())
                #expect(throws: AgentVMError.self) { try store.saveRevision(source: draft, replacing: base) }
                #expect(throws: AgentVMError.self) { try store.save(source: draft, name: "Premature Proof") }
                try #require(try store.revisions() == bases)
                second = try await startOfflineQueue(runtime)
                try runtime.request(.console, boot: second)
            }
            let reconnected = try await waitForRefresh(runtime, boot: second, restarted: true)
            try #require(first.guestBoot != reconnected.guestBoot && first.consoleUser == reconnected.consoleUser)
            try await runtime.waitForCleanShutdown(bootID: second.id, timeout: .seconds(130))
            try #require(runtime.refreshIsReadyToSave())
            let saved =
                try fork
                ? store.save(source: draft, name: "AgentVM Proof — Queue Fork")
                : store.saveRevision(source: draft, replacing: base)
            bases.append(saved)
            let completed = try #require(try library.records().first { $0.id == draft.id })
            records[records.count - 1] = completed
            try #require(completed.refreshSourceRevisionID == nil && saved.sourceVMID == draft.id)
            try #require(saved.number == (fork ? 1 : base.number + 1))
            try #require(fork ? saved.originRevisionID == base.id : saved.lineage?.predecessorID == base.id)
            let current = try store.currentRevisions()
            try #require(current.contains(saved) && current.contains(base) == fork)
            var options = VMCloneOptions(base: saved)
            options.name = fork ? "AgentVM Proof — Fork Copy" : "AgentVM Proof — Revision Copy"
            let clone = try await clones.createVM(from: saved, options: options)
            records.append(clone)
            try #require(clone.baseRevisionID == saved.id)
            try #require(try VMRuntime(library: library, record: clone).installationQueue.read().jobs.isEmpty)
            if fork {
                let source = VMRuntime(library: library, record: completed)
                try #require(source.hasCleanShutdown(bootID: second.id))
                try source.editStoppedQueue(
                    .installOnline(.commandLineTools), revision: source.installationQueue.read().revision)
                var copyOptions = VMCloneOptions(vm: completed)
                copyOptions.name = "AgentVM Proof — Pending Work Copy"
                let copy = try await clones.createVM(from: completed, options: copyOptions)
                records.append(copy)
                try #require(try source.installationQueue.read().waiting.count == 1)
                try #require(try VMRuntime(library: library, record: copy).installationQueue.read().jobs.isEmpty)
                try work.removeCloneWorkspace(
                    matching: checkpoint, records: records, revisions: bases, workspace: .installerLibrary)
            }
        } catch {
            try await retireUnavailableGuest(runtime)
            try work.removeCloneWorkspace(
                matching: checkpoint, records: records, revisions: bases, workspace: .installerLibrary)
            throw error
        }
    }

    private func waitForRefresh(
        _ runtime: VMRuntime, boot: VMBoot, restarted: Bool
    ) async throws -> GuestSetupPlan.RestartEvidence {
        let deadline = ContinuousClock.now + .seconds(80)
        while .now < deadline {
            let current = try #require(runtime.status())
            try #require(current.id == boot.id && !current.networkConnected && current.guestCommandSocket == nil)
            if let progress = try runtime.readRefreshProgress(), progress.softwarePending == false,
                let evidence = restarted ? progress.verifiedGuest : progress.restart.baseline,
                current.liveGuestBuild()?.session.guestBoot == evidence.guestBoot
            {
                return evidence
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw AgentVMError("The refresh did not record the expected restart evidence.")
    }

    private func verifyQueueCloneIsolation(
        _ other: VMRuntime, item: GuestInstallerItem, work: AssistedRestoreCheckpoint,
        checkpoint: AssistedRestoreCheckpoint.Record
    ) async throws {
        let records = try work.library.records()
        let bases = try VMBaseStore(library: work.library).revisions()
        let base = try #require(bases.first)
        try other.editStoppedQueue(.add(item), revision: other.installationQueue.read().revision)
        var options = VMCloneOptions(base: base)
        options.name = "AgentVM Proof — Queue Isolation"
        let clone = try await VMCloneStore(library: work.library).createVM(from: other.record, options: options)
        let cloned = VMRuntime(library: work.library, record: clone)
        try #require(try cloned.installationQueue.read().jobs.isEmpty)
        try #require(try other.installationQueue.read().waiting.count == 1)
        try work.removeCloneWorkspace(
            matching: checkpoint, records: records + [clone], revisions: bases, workspace: .installerLibrary)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "console-free"))
    func runsOfflineInstallationQueueAcrossRestart() async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let work = try seed.openOwnedWorkspace(.installerLibrary)
        let records = try work.library.records()
        let bases = try VMBaseStore(library: work.library).revisions()
        let checkpoint = try #require(try work.reservation())
        try #require(records.count == 3 && bases.count == 1)
        let vms = try ["Disabled", "Enabled"].map { suffix in
            let record = try #require(records.first { $0.name == "AgentVM Proof — Installer Library " + suffix })
            try #require(record.baseRevisionID == bases.first?.id)
            return VMRuntime(library: work.library, record: record)
        }
        let vm = vms[0]
        let other = vms[1]
        let store = VMInstallerLibrary(library: work.library)
        let installers = checkout.appending(path: "agentvm/.agentvm/installers")
        let items = try await Task.detached {
            try ["0.172.0", "0.177.3"].map { version in
                if let item = try store.catalog().first(where: { $0.version == version }) { return item }
                let archive = installers.appending(path: "codex-package-aarch64-apple-darwin-\(version).tar.gz")
                return try store.importInstaller(archive)
            }
        }.value
        do {
            let started = try await startOfflineQueue(vm)
            let isolated = try await startOfflineQueue(other)
            let first = try await readyForQueue(vm, boot: started)
            let queue = vm.installationQueue
            try await vm.editQueue(.pause(true), revision: queue.read().revision, boot: first)
            try await vm.install(items[0], boot: first)
            let initial = try queue.read()
            let firstJob = try #require(initial.jobs.first)
            try await vm.editQueue(.add(items[1], after: firstJob.id), revision: initial.revision, boot: first)
            let pending = try queue.read()
            try #require(pending.paused && pending.waiting.count == 2)
            try await vm.editQueue(.pause(false), revision: pending.revision, boot: first)
            let claimed = try await waitForQueue(vm, boot: first) { $0.running?.id == firstJob.id }
            try await vm.editQueue(.pause(true), revision: queue.read().revision, boot: first)
            let completed = try await waitForQueue(vm, boot: first) {
                $0.jobs.first?.state == .verified && $0.waiting.count == 1
            }
            try #require(completed.paused && completed.jobs.first?.observedVersion == "0.172.0")
            try #require(try other.installationQueue.read().jobs.isEmpty)
            try #require(other.status()?.id == isolated.id && other.status()?.installer == nil)
            try vm.request(.stop, boot: first)
            try await vm.waitForCleanShutdown(bootID: first.id)
            // Restore the durable pre-result snapshot to simulate a lost receipt after the real install.
            var interrupted = claimed
            try interrupted.edit(.pause(true), revision: interrupted.revision)
            try vm.library.write(interrupted, to: vm.directory.appending(path: "installation-queue.json"))
            let restarted = try await startOfflineQueue(vm)
            let recovered = try await waitForQueue(vm, boot: restarted) { $0.jobs.first?.state == .verified }
            try #require(recovered.paused && recovered.waiting.count == 1)
            try #require(recovered.jobs.first?.attempt == claimed.running?.attempt)
            try #require(vm.status()?.installer == nil)
            try await vm.editQueue(.pause(false), revision: recovered.revision, boot: restarted)
            let finished = try await waitForQueue(vm, boot: restarted) {
                $0.jobs.last?.state == .verified
                    && GuestSoftwareInventory.read(from: vm.directory)?.entries.contains(where: {
                        $0.id == "codex" && $0.version == "0.177.3"
                    }) == true
            }
            try #require(finished.jobs.map(\.observedVersion) == ["0.172.0", "0.177.3"])
            try await vm.editQueue(.checkXcode, revision: finished.revision, boot: restarted)
            let deadline = ContinuousClock.now + .seconds(45)
            while .now < deadline, try vm.installationQueue.read().jobs.last?.state != .failed {
                try await Task.sleep(for: .milliseconds(250))
            }
            let check = try #require(try vm.installationQueue.read().jobs.last)
            try #require(check.firstLaunchCheck && check.media == nil && check.state == .failed)
            try #require(vm.status()?.installer?.request == finished.jobs.last?.attempt)
            try #require(vm.status()?.guestCommandSocket == nil)
            try #require(other.status()?.id == isolated.id && other.status()?.installer == nil)
            try #require(try other.installationQueue.read().jobs.isEmpty)
            for (runtime, boot) in [(vm, restarted), (other, isolated)] {
                try runtime.request(.stop, boot: boot)
                try await runtime.waitForCleanShutdown(bootID: boot.id)
            }
            try work.removeCloneWorkspace(
                matching: checkpoint, records: records, revisions: bases, workspace: .installerLibrary)
        } catch {
            for runtime in vms { try await retireUnavailableGuest(runtime) }
            throw error
        }
    }

    private func startOfflineQueue(_ vm: VMRuntime) async throws -> VMBoot {
        let boot = try await vm.start(showConsole: false, offline: true, guestCommands: false)
        return try await readyForQueue(vm, boot: boot)
    }

    private func readyForQueue(_ vm: VMRuntime, boot: VMBoot) async throws -> VMBoot {
        let deadline = ContinuousClock.now + .seconds(90)
        while .now < deadline {
            if let current = vm.status(), current.id == boot.id, let report = current.liveGuestBuild(),
                report.supportsQueue == true, let offered = report.offered,
                !report.installed.needsUpdate(from: offered), current.guestUpdate?.pending != true
            {
                try #require(current.consoleVisible == false && current.guestCommandSocket == nil)
                try #require(!current.networkConnected)
                return current
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw AgentVMError("Guest did not report installation queue support.")
    }

    private func waitForQueue(
        _ vm: VMRuntime, boot: VMBoot, expectedFailure: Bool = false, until: (GuestInstallationQueue) -> Bool
    ) async throws -> GuestInstallationQueue {
        let deadline = ContinuousClock.now + .seconds(95)
        while .now < deadline {
            let current = try #require(vm.status())
            try #require(current.id == boot.id && current.consoleVisible == false)
            try #require(current.guestCommandSocket == nil && current.networkConnected == boot.networkConnected)
            if let failure = current.startupUpdateFailure { throw AgentVMError(failure) }
            let queue = try vm.installationQueue.read()
            if until(queue) { return queue }
            if !expectedFailure, queue.jobs.contains(where: { $0.state == .failed || $0.state == .interrupted }) {
                throw AgentVMError("Installation interrupted: \(queue.jobs.map(\.title))")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw AgentVMError("Timed out waiting for \(try vm.installationQueue.read().jobs.map(\.title)).")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "console-free"))
    func installsOfflineApplicationFormats() async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let work = try seed.openOwnedWorkspace(.installerLibrary)
        let records = try work.library.records()
        let bases = try VMBaseStore(library: work.library).revisions()
        let checkpoint = try #require(try work.reservation())
        try #require(records.count == 3 && bases.count == 1)
        let record = try #require(records.first { $0.name == "AgentVM Proof — Installer Library Disabled" })
        try #require(record.baseRevisionID == bases.first?.id)
        let vm = VMRuntime(library: work.library, record: record)
        let store = VMInstallerLibrary(library: work.library)
        let items = try makeProofApplications(in: store)
        do {
            let boot = try await vm.start(showConsole: false, offline: true, guestCommands: false)
            let deadline = ContinuousClock.now + .seconds(85)
            while .now < deadline, vm.status()?.liveGuestBuild()?.supportsInstallers != true {
                try await Task.sleep(for: .milliseconds(250))
            }
            for item in items {
                let current = try #require(vm.status())
                try #require(current.id == boot.id && current.guestCommandSocket == nil && !current.networkConnected)
                try await vm.install(item, boot: current)
                let limit = ContinuousClock.now + .seconds(75)
                while .now < limit {
                    let status = try #require(vm.status())
                    if status.installer?.phase == .failed { throw AgentVMError("Install failed for \(item.name).") }
                    if status.installer?.phase == .complete, status.installer?.item == item.id,
                        GuestSoftwareInventory.read(from: vm.directory)?.entries.contains(where: {
                            $0.id == "local.proof.\(item.kind.rawValue)"
                        }) == true
                    {
                        break
                    }
                    try await Task.sleep(for: .milliseconds(250))
                }
                try #require(.now < limit, "Unverified installation of \(item.name).")
            }
            try vm.request(.stop, boot: boot)
            try await vm.waitForCleanShutdown(bootID: boot.id)
            try work.removeCloneWorkspace(
                matching: checkpoint, records: records, revisions: bases, workspace: .installerLibrary)
        } catch {
            try await retireUnavailableGuest(vm)
            throw error
        }
    }

    private func makeProofApplications(
        in store: VMInstallerLibrary, multipleApps: Bool = false
    ) throws -> [GuestInstallerItem] {
        let root = store.library.root.appending(path: UUID().uuidString)
        let files = FileManager.default
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let formats = multipleApps ? ["zip"] : ["app", "zip", "dmg"]
        return try formats.map { format in
            let folder = root.appending(path: format)
            let app = folder.appending(path: "Nested/Proof-\(format).app")
            let executable = app.appending(path: "Contents/MacOS/Proof")
            try files.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: executable)
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
            let info = [
                "CFBundleIdentifier": "local.proof.\(format)", "CFBundleExecutable": "Proof",
                "CFBundleShortVersionString": "1.0.0",
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            try data.write(to: app.appending(path: "Contents/Info.plist"))
            if multipleApps {
                try files.copyItem(at: app, to: folder.appending(path: "Nested/Second.app"))
            }
            if format == "app" { return try store.importInstaller(app) }
            let archive = root.appending(path: "Proof.\(format)")
            let process = Process()
            process.currentDirectoryURL = folder
            process.executableURL = URL(filePath: format == "zip" ? "/usr/bin/ditto" : "/usr/bin/hdiutil")
            process.arguments =
                format == "zip"
                ? ["-c", "-k", "--keepParent", "Nested", archive.path]
                : ["create", "-srcfolder", folder.path, "-format", "UDZO", archive.path]
            try process.run()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0)
            return try store.importInstaller(archive)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "console-free"))
    func installsFromGuestWithoutManagerOrCommands() async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let work = try seed.openOwnedWorkspace(.installerLibrary)
        let records = try work.library.records()
        let bases = try VMBaseStore(library: work.library).revisions()
        try #require(records.count == 3 && bases.count == 1)
        let vms = try ["Disabled", "Enabled"].map { suffix in
            let record = try #require(records.first { $0.name == "AgentVM Proof — Installer Library " + suffix })
            try #require(record.baseRevisionID == bases.first?.id)
            return VMRuntime(library: work.library, record: record)
        }
        let catalog = VMInstallerLibrary(library: work.library)
        let installers = checkout.appending(path: "agentvm/.agentvm/installers")
        let archive = installers.appending(path: "codex-package-aarch64-apple-darwin-0.172.0.tar.gz")
        let original = try VMFileIdentity(of: archive)
        let item = try await Task.detached {
            if let existing = try catalog.catalog().first { return existing }
            return try catalog.importInstaller(archive)
        }.value
        try #require(item.version == "0.172.0")
        do {
            for vm in vms {
                let args = ["start", "--name", vm.record.name, "--headless", "--no-network", "--no-exec"]
                let result = try await command(args, in: work.library, seconds: 70)
                try #require(result.status == 0, "\(result.diagnostics)")
            }
            let deadline = ContinuousClock.now + .seconds(100)
            while .now < deadline, vms.contains(where: { $0.status()?.liveGuestBuild() == nil }) {
                try await Task.sleep(for: .milliseconds(250))
            }
            let boots = try vms.map { try #require($0.status()) }
            for boot in boots {
                try #require(!boot.networkConnected && boot.guestCommandSocket == nil && boot.installerShare == nil)
            }
            try vms[0].request(.console, boot: boots[0])
            let timeout = ContinuousClock.now + .seconds(190)
            var sawStaging = false
            while .now < timeout {
                let current = try #require(vms[0].status())
                let other = try #require(vms[1].status())
                try #require(current.id == boots[0].id && other.id == boots[1].id)
                try #require(!current.networkConnected && current.guestCommandSocket == nil && other.installer == nil)
                let first = vms[0].session(current.id).appending(path: "setup/installers")
                let second = vms[1].session(other.id).appending(path: "setup/installers")
                let staged = try FileManager.default.contentsOfDirectory(atPath: first.path)
                try #require(try FileManager.default.contentsOfDirectory(atPath: second.path).isEmpty)
                if !staged.isEmpty { sawStaging = true }
                if let progress = current.installer, !progress.busy {
                    try #require(progress.phase == .complete && progress.version == item.version)
                    try #require(sawStaging && staged.isEmpty)
                    try #require(try VMFileIdentity(of: archive) == original)
                    try #require(try catalog.catalog() == [item])
                    for (vm, boot) in zip(vms, boots) {
                        try vm.request(.stop, boot: boot)
                        try await vm.waitForCleanShutdown(bootID: boot.id)
                    }
                    return
                }
                try await Task.sleep(for: .milliseconds(200))
            }
            throw AgentVMError("The Guest installation was not confirmed.")
        } catch {
            for vm in vms { try await retireUnavailableGuest(vm) }
            throw error
        }
    }

    private func prepareClones(workspace: AssistedRestoreCheckpoint.Workspace, title: String) async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let account = VMGuestAccount(
            fullName: title + " Proof", username: "updateproof", installGuestAutomatically: true)
        let (work, leases) = try await seed.workingCopy(for: workspace, guestAccount: account)
        defer { for lease in leases.reversed() { lease.release() } }
        let checkpoint = try #require(try work.reservation())
        let source = try #require(try work.preparedVM(matching: checkpoint))
        let runtime = VMRuntime(library: work.library, record: source)
        let progress = RestoreProofProgress()
        progress.show()
        defer { progress.close() }
        _ = try await VMGuestSetupCoordinator(runtime: runtime).runAutomaticSetup(
            password: UUID().uuidString + "aA7!", until: .retired
        ) { phase in progress.title = phase.rawValue }
        let donor = try useRetiredDonor(runtime, work: work, matching: checkpoint)
        let base = try VMBaseStore(library: work.library).save(source: donor, name: "AgentVM Proof — \(title) Base")
        for name in ["Disabled", "Enabled"] {
            var options = VMCloneOptions(base: base)
            options.name = "AgentVM Proof — \(title) " + name
            _ = try await VMCloneStore(library: work.library).createVM(from: base, options: options)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "console-free"))
    func upgradesOfflineCodexFromManager() async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let work = try seed.openOwnedWorkspace(.installerLibrary)
        let records = try work.library.records()
        let bases = try VMBaseStore(library: work.library).revisions()
        let checkpoint = try #require(try work.reservation())
        try #require(records.count == 3 && bases.count == 1)
        let record = try #require(records.first { $0.name == "AgentVM Proof — Installer Library Disabled" })
        try #require(record.baseRevisionID == bases.first?.id)
        let vm = VMRuntime(library: work.library, record: record)
        let store = VMInstallerLibrary(library: work.library)
        let installers = checkout.appending(path: "agentvm/.agentvm/installers")
        let archive = installers.appending(path: "codex-package-aarch64-apple-darwin-0.177.3.tar.gz")
        let selected = try await Task.detached {
            if let existing = try store.catalog().first(where: { $0.version == "0.177.3" }) { return existing }
            return try store.importInstaller(archive)
        }.value
        do {
            let start = ["start", "--name", record.name, "--headless", "--no-network", "--no-exec"]
            let result = try await command(start, in: work.library, seconds: 65)
            try #require(result.status == 0, "\(result.diagnostics)")
            let boot = try #require(vm.status())
            let deadline = ContinuousClock.now + .seconds(85)
            while .now < deadline {
                let inventory = GuestSoftwareInventory.read(from: vm.directory)
                if vm.status()?.liveGuestBuild()?.supportsInstallers == true,
                    inventory?.entries.contains(where: { $0.id == "codex" }) == true
                {
                    break
                }
                try await Task.sleep(for: .milliseconds(250))
            }
            let before = try #require(GuestSoftwareInventory.read(from: vm.directory))
            try #require(before.entries.contains { $0.id == "codex" && $0.version == "0.172.0" })
            let model = ManagerModel(library: work.library)
            model.reload()
            model.selection = record.id
            let window = NSWindow(contentViewController: NSHostingController(rootView: ManagerView(model: model)))
            window.title = "AgentVM — Installer Library Proof"
            window.setContentSize(.init(width: 920, height: 750))
            window.makeKeyAndOrderFront(nil)
            defer { window.close() }
            let timeout = ContinuousClock.now + .seconds(150)
            while .now < timeout {
                let status = try #require(vm.status())
                try #require(status.id == boot.id && !status.networkConnected && status.guestCommandSocket == nil)
                if status.installer?.phase == .failed {
                    throw AgentVMError("Guest could not install the selected item.")
                }
                if status.installer?.phase == .complete, let after = GuestSoftwareInventory.read(from: vm.directory),
                    after.observedAt > before.observedAt,
                    after.entries.contains(where: { $0.id == "codex" && $0.version == selected.version })
                {
                    try #require(status.installer?.item == selected.id)
                    try #require(status.consoleVisible == false)
                    let media = vm.session(boot.id).appending(path: "setup/installers")
                    try #require(try FileManager.default.contentsOfDirectory(atPath: media.path).isEmpty)
                    try vm.request(.stop, boot: status)
                    try await vm.waitForCleanShutdown(bootID: boot.id)
                    try #require(GuestSoftwareInventory.read(from: vm.directory) == after)
                    try work.removeCloneWorkspace(
                        matching: checkpoint, records: records, revisions: bases, workspace: .installerLibrary)
                    return
                }
                try await Task.sleep(for: .milliseconds(250))
            }
            throw AgentVMError("The Manager upgrade was not verified.")
        } catch {
            try await retireUnavailableGuest(vm)
            throw error
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "console-free"))
    func updatesOfflineBeforeGrantingCommands() async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let work = try seed.openOwnedWorkspace(.guestUpdate)
        let checkpoint = try #require(try work.reservation())
        let records = try work.library.records()
        let bases = try VMBaseStore(library: work.library).revisions()
        try #require(records.count == 3 && bases.count == 1)
        let base = try #require(bases.first)
        let vms = try ["Disabled", "Enabled"].map { suffix in
            let record = try #require(records.first { $0.name == "AgentVM Proof — Guest Update " + suffix })
            try #require(record.baseRevisionID == base.id)
            return VMRuntime(library: work.library, record: record)
        }
        let disabled = vms[0]
        let enabled = vms[1]
        let start = ["start", "--name", enabled.record.name, "--headless", "--no-network"]
        let withoutUpdate = try await command(start + ["--no-guest-update"], in: work.library, seconds: 65)
        try #require(withoutUpdate.status == 0, "\(withoutUpdate.diagnostics)")
        let deadline = ContinuousClock.now + .seconds(70)
        while enabled.status()?.canUpdateGuest != true, .now < deadline {
            try await Task.sleep(for: .milliseconds(250))
        }
        let original = try #require(enabled.status())
        try #require(original.canUpdateGuest && original.guestUpdate == nil)
        let prior = try #require(original.liveGuestBuild())
        let offered = try #require(prior.offered)
        let status = ["status", "--name", enabled.record.name]
        let summary = try await command(status, in: work.library)
        try #require(summary.status == 0 && summary.text.contains(prior.installed.label))
        try #require(summary.text.contains(offered.label) && !summary.text.contains(offered.details))
        let details = try await command(status + ["--details"], in: work.library)
        try #require(details.status == 0 && details.text.contains(prior.installed.details))
        try #require(details.text.contains(offered.details))
        let first = try await disabled.start(showConsole: false, offline: true, guestCommands: false)
        let replacement = try await waitForStartupUpdate(disabled, target: offered.identity)
        try #require(replacement.id == first.id && replacement.guestCommandReadiness == nil)
        try #require(replacement.guestCommandSocket == nil)
        let unaffected = try #require(enabled.status())
        try #require(unaffected.id == original.id && unaffected.guestUpdate == nil)
        try #require(unaffected.liveGuestBuild()?.session == prior.session)
        try enabled.request(.stop, boot: original)
        try await enabled.waitForCleanShutdown(bootID: original.id)
        let result = try await command(
            start + ["--allow-exec", "--wait-for-guest"], in: work.library, seconds: 160)
        try #require(result.status == 0, "\(result.diagnostics)")
        let ready = try await waitForStartupUpdate(enabled, target: offered.identity)
        try #require(ready.id != original.id && ready.guestCommandReadiness == .ready)
        let probe = try await command(
            ["exec", "--name", enabled.record.name, "--", "/usr/bin/true"], in: work.library)
        try #require(probe.status == 0)
        for vm in vms {
            let boot = try #require(vm.status())
            try vm.request(.stop, boot: boot)
            try await vm.waitForCleanShutdown(bootID: boot.id)
        }
        try work.removeCloneWorkspace(
            matching: checkpoint, records: records, revisions: bases, workspace: .guestUpdate)
    }

    private func waitForStartupUpdate(_ vm: VMRuntime, target: Data?) async throws -> VMBoot {
        let deadline = ContinuousClock.now + .seconds(85)
        while .now < deadline {
            let boot = try #require(vm.status())
            try #require(!boot.networkConnected && boot.consoleVisible == false)
            if let failure = boot.startupUpdateFailure { throw AgentVMError(failure) }
            if boot.guestUpdate == .updated, let report = boot.liveGuestBuild() {
                try #require(report.installed.identity == target && !boot.canUpdateGuest)
                return boot
            }
            try #require(boot.guestCommandReadiness != .ready)
            try await Task.sleep(for: .milliseconds(150))
        }
        throw AgentVMError("Timed out waiting for the signed Guest replacement.")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "console-free"))
    func updatesTwoOfflineGuestsWithoutOpeningAConsole() async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let work = try seed.openOwnedWorkspace(.guestUpdate)
        let checkpoint = try #require(try work.reservation())
        let records = try work.library.records()
        let bases = try VMBaseStore(library: work.library).revisions()
        try #require(records.count == 3 && bases.count == 1)
        let base = try #require(bases.first)
        let vms = try ["Disabled", "Enabled"].map { suffix in
            let record = try #require(records.first { $0.name == "AgentVM Proof — Guest Update " + suffix })
            try #require(record.baseRevisionID == base.id)
            return VMRuntime(library: work.library, record: record)
        }
        let progress = RestoreProofProgress()
        progress.show()
        defer { progress.close() }
        do {
            let first = try await updateProofBoot(vms[0], commands: false)
            let second = try await updateProofBoot(vms[1], commands: true)
            let model = ManagerModel(library: work.library)
            model.reload()
            model.selection = vms[0].record.id
            let window = NSWindow(contentViewController: NSHostingController(rootView: ManagerView(model: model)))
            window.title = "AgentVM — Guest Update Proof"
            window.setContentSize(.init(width: 920, height: 750))
            window.makeKeyAndOrderFront(nil)
            defer { window.close() }
            progress.title = "Cancel the first update, then approve it in Manager."
            let deadline = ContinuousClock.now + .seconds(100)
            while .now < deadline, vms[0].status()?.guestUpdate != .updated {
                try await Task.sleep(for: .milliseconds(250))
            }
            try await checkUpdate(vms[0], original: first, commands: false)
            let unaffected = try #require(vms[1].status())
            try #require(unaffected.id == second.id && unaffected.guestCommandReadiness == .ready)
            try #require(unaffected.liveGuestBuild() == second.liveGuestBuild(at: second.lastGuestContact ?? 0))
            try #require(unaffected.guestUpdate == nil && unaffected.consoleVisible == false)
            progress.title = "Updating the second VM with Guest Commands enabled…"
            try await vms[1].approveGuestUpdate(unaffected)
            try await checkUpdate(vms[1], original: second, commands: true)
            for vm in vms {
                let boot = try #require(vm.status())
                try vm.request(.stop, boot: boot)
                try await vm.waitForCleanShutdown(bootID: boot.id)
            }
        } catch {
            for vm in vms where vm.status() != nil {
                if let boot = vm.status() {
                    try vm.request(.stop, boot: boot)
                    try await vm.waitForCleanShutdown(bootID: boot.id)
                }
            }
            throw error
        }
        try work.removeCloneWorkspace(
            matching: checkpoint, records: records, revisions: bases, workspace: .guestUpdate)
    }

    private func updateProofBoot(_ vm: VMRuntime, commands: Bool) async throws -> VMBoot {
        let started = try await vm.start(
            showConsole: false, offline: true, guestCommands: commands, skipGuestUpdate: true)
        let deadline = ContinuousClock.now + .seconds(75)
        while .now < deadline {
            let boot = try #require(vm.status())
            try #require(boot.id == started.id && !boot.networkConnected && boot.consoleVisible == false)
            if boot.canUpdateGuest, !commands || boot.guestCommandReadiness == .ready {
                let status = try await command(["status", "--name", vm.record.name], in: vm.library)
                try #require(status.status == 0 && status.text.contains("Update Guest"))
                return boot
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        let current = try #require(vm.status())
        throw AgentVMError("Update unavailable. \(current.guestStatus) \(current.guestGuidance ?? "")")
    }

    private func checkUpdate(_ vm: VMRuntime, original: VMBoot, commands: Bool) async throws {
        let before = try #require(original.guestBuild)
        let deadline = ContinuousClock.now + .seconds(55)
        while .now < deadline {
            let boot = try #require(vm.status())
            try #require(boot.id == original.id && !boot.networkConnected && boot.consoleVisible == false)
            if boot.guestUpdate == .unconfirmed { throw AgentVMError("Replacement could not be confirmed.") }
            if boot.guestUpdate == .updated, let report = boot.liveGuestBuild() {
                try #require(report.session.app != before.session.app)
                try #require(report.installed.identity == before.offered?.identity)
                try #require(!boot.canUpdateGuest)
                try #require(boot.guestCommandReadiness == (commands ? .revoked : nil))
                let status = try await command(["status", "--name", vm.record.name], in: vm.library)
                try #require(status.status == 0 && status.text.contains("updated and reconnected"))
                try #require(status.text.contains(commands ? "Ended for this run" : "Disabled"))
                return
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw AgentVMError("No fresh Guest build was reported.")
    }

    @Test func matchesVMNamesLikeBaseNamesWithoutSelectingATestRunOrAmbiguousVM() throws {
        let library = VMLibrary(root: FileManager.default.temporaryDirectory)
        let original = VMRecord(
            id: UUID(), name: "Proof", release: "27.3", build: "proof", diskGiB: 80, cpuCount: 4, memoryGiB: 8)
        var test = original
        test.name = "PROOF"
        test.temporaryTest = true
        let visible = [test, original]
        #expect(try VMCommand.findVM(named: "PROOF", in: visible, library: library) == original)
        #expect(try VMCommand.findVM(named: "Ｐｒｏｏｆ", in: visible, library: library) == original)
        #expect(throws: AgentVMError.self) { try VMCommand.findVM(named: "PROOF", in: [test], library: library) }
        var other = original
        other.name = "proof"
        let ambiguous = [other, original]
        #expect(try VMCommand.findVM(named: "Proof", in: ambiguous, library: library) == original)
        #expect(throws: AgentVMError.self) { try VMCommand.findVM(named: "PROOF", in: ambiguous, library: library) }
        #expect(throws: AgentVMError.self) {
            try VMCommand.findVM(named: "Proof", in: [original, original], library: library)
        }
    }

    @Test func parsesGuestWaitAndKeepsExecOptIn() throws {
        #expect(try VMStartFlags(["--no-guest-update"][...]).skipGuestUpdate)
        #expect(try !VMStartFlags([]).skipGuestUpdate)
        let arguments = ["--headless", "--allow-exec", "--wait-for-guest", "--guest-timeout", "15"]
        let flags = try VMStartFlags(arguments[...])
        #expect(flags.headless && flags.wait && flags.guestCommands == true && flags.timeout == 15)
        #expect(throws: AgentVMError.self) { try VMStartFlags(["--no-exec", "--wait-for-guest"][...]) }
        #expect(throws: AgentVMError.self) { try VMStartFlags(["--guest-timeout", "15"][...]) }
        #expect(throws: AgentVMError.self) { try VMStartFlags(["--allow-exec", "--no-exec"][...]) }
        let original = VMRecord(
            id: UUID(), name: name, release: "27.3", build: "proof", diskGiB: 80, cpuCount: 4, memoryGiB: 8)
        let saved = try JSONDecoder().decode(VMRecord.self, from: JSONEncoder().encode(original))
        #expect(!saved.allowsGuestCommandsOnStart)
        var enabled = saved
        enabled.guestCommandsOnStart = true
        #expect(!VMCloneOptions(vm: enabled).guestCommandsOnStart)
        #expect(!VMCloneOptions(upgrading: enabled).guestCommandsOnStart)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "console-free"))
    func timesOutAndInterruptsGuestWaitWithoutStoppingTheVM() async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        let (work, leases) = try await seed.workingCopy(for: .guestWait)
        defer { for lease in leases.reversed() { lease.release() } }
        let checkpoint = try #require(try work.reservation())
        let original = try #require(try work.preparedVM(matching: checkpoint))
        let proofName = "AgentVM Proof — Guest Readiness"
        try VMRuntime(library: work.library, record: original).rename(proofName)
        let record = try #require(try work.library.records().first { $0.id == original.id })
        let runtime = VMRuntime(library: work.library, record: record)
        let start = ["start", "--name", proofName, "--headless", "--no-network", "--wait-for-guest"]
        do {
            var bootID: UUID?
            let interrupted = try await command(start + ["--allow-exec"], in: work.library) { process, _ in
                let deadline = ContinuousClock.now + .seconds(60)
                while runtime.status() == nil, process.isRunning, .now < deadline {
                    try await Task.sleep(for: .milliseconds(100))
                }
                bootID = try #require(runtime.status()).id
                try #require(process.isRunning)
                process.interrupt()
            }
            let boot = try #require(runtime.status())
            #expect(boot.id == bootID && (interrupted.status == SIGINT || interrupted.status == 128 + SIGINT))
            #expect(boot.guestCommandReadiness == .waiting && boot.consoleVisible == false)
            let timeout = try await command(start + ["--guest-timeout", "1"], in: work.library)
            #expect(timeout.status != 0 && timeout.diagnostics.contains("The VM is still running"))
            #expect(runtime.status()?.id == boot.id)
        } catch {
            try await retireUnavailableGuest(runtime)
            throw error
        }
        try await retireUnavailableGuest(runtime)
        try work.removeCloneWorkspace(matching: checkpoint, records: [record], revisions: [], workspace: .guestWait)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "console-free"))
    func startsOfflineWaitsAndExecutesWithAndWithoutATerminal() async throws {
        let seed = try AssistedRestoreCheckpoint()
        defer { seed.operationLock.release() }
        try discardFailedDonor(in: seed)
        let account = VMGuestAccount(
            fullName: "Console-Free Proof", username: "execproof", installGuestAutomatically: true)
        let (work, leases) = try await seed.workingCopy(for: .consoleFree, guestAccount: account)
        defer { for lease in leases.reversed() { lease.release() } }
        let checkpoint = try #require(try work.reservation())
        let prepared = try #require(try work.preparedVM(matching: checkpoint))
        let library = work.library
        let sourceRuntime = VMRuntime(library: library, record: prepared)
        let progress = RestoreProofProgress()
        progress.title = "Preparing the console-free proof guest…"
        progress.show()
        defer { progress.close() }
        let password = UUID().uuidString + "aA7!"
        _ = try await VMGuestSetupCoordinator(runtime: sourceRuntime).runAutomaticSetup(
            password: password, until: .retired
        ) { phase in
            progress.title = phase.rawValue
        }
        let source = try useRetiredDonor(sourceRuntime, work: work, matching: checkpoint)

        let base = try VMBaseStore(library: library).save(source: source, name: "AgentVM Proof — Console-Free Base")
        let created = try await command(
            ["create", "--base", base.name, "--name", name, "--exec", "enabled"], in: library)
        try #require(created.status == 0, "\(created.diagnostics)")
        let clone = try #require(try library.records().first { $0.name == name })
        let runtime = VMRuntime(library: library, record: clone)
        try #require(clone.allowsGuestCommandsOnStart)
        do {
            try await verifyStartupAndCommands(runtime, progress: progress, proofPassword: password)
        } catch {
            try await retireUnavailableGuest(runtime)
            try work.removeCloneWorkspace(
                matching: checkpoint, records: [source, clone], revisions: [base], workspace: .consoleFree)
            throw error
        }
        try work.removeCloneWorkspace(
            matching: checkpoint, records: [source, clone], revisions: [base], workspace: .consoleFree)
    }

    private func verifyStartupAndCommands(
        _ runtime: VMRuntime, progress: RestoreProofProgress, proofPassword: String
    ) async throws {
        let library = runtime.library
        progress.title = "Starting the disposable clone and verifying guest commands…"
        let start = ["start", "--name", name, "--headless", "--no-network"]
        let declined = try await command(start + ["--no-exec", "--wait-for-guest"], in: library)
        #expect(declined.status != 0 && runtime.status() == nil)
        let started = try await command(
            start + ["--wait-for-guest", "--guest-timeout", "120"], in: library, seconds: 180)
        try #require(started.status == 0, "\(started.diagnostics)")
        let boot = try #require(runtime.status())
        try #require(!boot.networkConnected && boot.networkAttached == false && boot.guestCommandReadiness == .ready)
        #expect(boot.consoleVisible == false)

        let exec = ["exec", "--name", name]
        let input = Data((0..<131_072).map { UInt8(truncatingIfNeeded: $0) })
        let streamed = try await command(
            exec + ["--", "/bin/sh", "-c", "/usr/bin/tee /dev/stderr; printf proof-stderr >&2; exit 37"],
            in: library, input: input)
        #expect(streamed.status == 37)
        #expect(streamed.output == input)
        #expect(streamed.errorOutput == input + Data("proof-stderr".utf8))
        try await verifyBackpressure(exec, in: library, progress: progress)
        let wrong = try await command(["exec", "--name", name + " Other", "--", "/usr/bin/true"], in: library)
        #expect(wrong.status != 0 && wrong.diagnostics.contains("No VM named"))
        let socket = try #require(boot.guestCommandSocket)
        let wrongBoot = VMGuestCommandLocal.Selection(
            version: GuestExecWire.version, vm: runtime.record.id, boot: UUID())
        let (descriptor, reply) = try VMGuestCommandLocal.connect(
            path: socket, selecting: wrongBoot, deadline: .now + .seconds(3))
        close(descriptor)
        #expect(reply == .wrongVM)

        let background = try await command(
            exec + ["--", "/bin/sh", "-c", "sleep 5 & exit 37"], in: library, seconds: 4)
        #expect(background.status == 37)

        let terminal = try ProofGuestTerminal(
            command: checkout.appending(path: "agentctl"), library: library.root, name: name)
        defer { terminal.stop() }
        try await terminal.expect("PROOF_READY")
        try terminal.resize(rows: 42, columns: 93)
        try terminal.write(Array("stty size\n".utf8))
        try await terminal.expect("42 93")
        try terminal.write(Array("sleep 30\n".utf8))
        try await Task.sleep(for: .milliseconds(250))
        try terminal.write([3])
        try terminal.write(Array("echo PROOF_$((1 + 1))\n".utf8))
        try await terminal.expect("PROOF_2")
        try terminal.write(Array("exit 19\n".utf8))
        try await terminal.expect("PROOF_RESTORED_19")
        try await terminal.awaitExit()
        #expect(runtime.status()?.id == boot.id)
        #expect(runtime.status()?.consoleVisible == false)

        progress.title = "Opening the console for the same boot…"
        let opened = try await command(["console", "--name", name], in: library)
        try #require(opened.status == 0)
        let deadline = ContinuousClock.now + .seconds(8)
        while runtime.status()?.consoleVisible != true, .now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(runtime.status()?.consoleVisible == true && runtime.status()?.id == boot.id)
        progress.title = "Shutting down the proof guest from macOS…"
        _ = try await command(
            exec + ["--", "/usr/bin/sudo", "-S", "-p", "", "/sbin/shutdown", "-h", "now"],
            in: library, input: Data((proofPassword + "\n").utf8))
        try await awaitStopped(runtime, boot: boot)

        let overridden = try await command(start + ["--no-exec"], in: library, seconds: 65)
        try #require(overridden.status == 0, "\(overridden.diagnostics)")
        let disabled = try #require(runtime.status())
        #expect(disabled.id != boot.id && disabled.guestCommandSocket == nil)
        #expect(try library.records().first(where: { $0.id == runtime.record.id })?.allowsGuestCommandsOnStart == true)
        let shouldWait = try await command(start + ["--wait-for-guest"], in: library)
        #expect(shouldWait.status != 0 && runtime.status()?.id == disabled.id)
        let stopped = try await command(["stop", "--name", name], in: library)
        try #require(stopped.status == 0 && stopped.text.contains("Guest shutdown requested"))
        progress.title = "Removing the disposable proof clone…"
        try await retireUnavailableGuest(runtime)
    }

    private func verifyBackpressure(_ exec: [String], in library: VMLibrary, progress: RestoreProofProgress)
        async throws
    {
        progress.title = "Checking stalled command input and output…"
        let input = Data(repeating: 0, count: 8 * 1_048_576)
        let blockedInput = try await command(
            exec + ["--", "/bin/sh", "-c", "echo $$; exec /bin/sleep 45"], in: library, input: input
        ) { process, outputFile in
            try await waitForOutput(at: outputFile)
            try await Task.sleep(for: .milliseconds(500))
            process.terminate()
        }
        try await verifyCancellation(
            blockedInput, pidOutput: blockedInput.text, direction: "stdin", exec: exec, in: library)

        let blockedOutput = try await command(
            exec + ["--", "/bin/sh", "-c", "echo $$ >&2; sleep 1; exec /usr/bin/yes output"],
            in: library, hold: .cancelAfter(.seconds(2)))
        try await verifyCancellation(
            blockedOutput, pidOutput: blockedOutput.diagnostics, direction: "stdout", exec: exec, in: library)

        let delayed = try await command(
            exec + ["--", "/bin/sh", "-c", "sleep 35; wc -c || exit; printf final-out; printf final-err >&2; exit 37"],
            in: library, input: input, seconds: 60)
        #expect(delayed.status == 37)
        #expect(delayed.text.trimmingCharacters(in: .whitespacesAndNewlines) == "8388608\nfinal-out")
        #expect(delayed.diagnostics == "final-err")

        let writer =
            "echo writing >&2; sleep 1; dd if=/dev/zero bs=1048576 count=8 2>/dev/null; "
            + "printf final-out; printf final-err >&2; exit 37"
        let slowOutput = try await command(
            exec + ["--", "/bin/sh", "-c", writer], in: library, hold: .readAfter(.seconds(35)))
        #expect(slowOutput.status == 37)
        #expect(slowOutput.output == input + Data("final-out".utf8))
        #expect(slowOutput.diagnostics == "writing\nfinal-err")
    }

    private func verifyCancellation(
        _ result: Result, pidOutput: String, direction: String, exec: [String], in library: VMLibrary
    ) async throws {
        let pid = try #require(Int32(pidOutput.trimmingCharacters(in: .newlines)))
        let awaitDeath = """
            for attempt in 1 2 3; do
                kill -0 "$1" 2>/dev/null || exit 0
                sleep 1
            done
            ps -o pid=,ppid=,stat=,comm= -p "$1"
            exit 1
            """
        let cancellation = try await command(
            exec + ["--", "/bin/sh", "-c", awaitDeath, "proof", String(pid)],
            in: library)
        #expect(result.status == 128 + SIGTERM)
        let diagnostic = "\(direction) blocked: \(cancellation.text) \(cancellation.diagnostics)"
        try #require(cancellation.status == 0, "\(diagnostic)")
    }

    private func awaitStopped(_ runtime: VMRuntime, boot: VMBoot) async throws {
        let deadline = ContinuousClock.now + .seconds(75)
        while VMFileLock.isHeld(at: runtime.lock), .now < deadline {
            try await Task.sleep(for: .milliseconds(250))
        }
        try #require(runtime.hasCleanShutdown(bootID: boot.id), "The guest did not record a clean shutdown.")
    }
}
