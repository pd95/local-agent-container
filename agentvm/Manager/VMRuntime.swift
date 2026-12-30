import AppKit
import Darwin
import Foundation
import SwiftUI
import Virtualization

struct VMAttention: Identifiable, Equatable, Sendable {
    enum Reason: String, Sendable {
        case installation, shutdown, unattendedUse, names
    }

    struct ID: Hashable, Sendable {
        let vm: UUID
        let boot: UUID
        let workflow: UUID
        let reason: Reason
    }

    let id: ID
    let message: String
    let actionable: Bool

    var action: String { "Open Console" }
}

struct VMBoot: Codable, Equatable, Sendable {
    struct ClockReading: Codable, Equatable, Sendable {
        let guestBoot: UUID
        let observedAt: TimeInterval
        let minutes: Int
        let confirmed: Bool
    }

    enum Shutdown: String, Codable, Sendable {
        case waiting, forceAvailable, forcing
    }

    enum InstallerShare: String, Codable, Sendable {
        case pending, attached, unavailable
    }

    let id: UUID
    var networkConnected: Bool
    var shutdown: Shutdown?
    var shutdownID: UUID?
    var shutdownHint: String?
    var shutdownFailure: String?
    var shutdownSession: GuestShutdown.Session?
    var administrator: GuestAdministratorVerification.Status?
    var administratorControl: String?
    var lastGuestContact: TimeInterval?
    var waitingForFirstGuestUntil: TimeInterval?
    var waitingForFirstBuildUntil: TimeInterval?
    var guestDetails: GuestDetails?
    var guestSystem: VMGuestSystem?
    var guestBuild: GuestBuild.Report?
    var guestBuildObservedAt: TimeInterval?
    var sessionSettings: GuestSessionSettings?
    var workspace: GuestWorkspace.Request?
    var projectReport: GuestWorkspace.Report?
    var projectReportTime: TimeInterval?
    var activeShares: [VMSharedFolder]?
    var mountIDs: [UUID: UUID]?
    var retiredProjects: [GuestWorkspace.Project]?
    var disconnectedShares: [VMSharedFolder]?
    var unconfirmedShare: VMSharedFolder?
    var computerName: GuestComputerName.Reading?
    var unattendedUse: GuestSetupPlan.UnattendedUse?
    var lockReview: GuestComputerName.LockReview?
    var guestUpdateControl: String?
    var pendingInstallerJob: UUID?
    var installer: GuestInstallerWire.Progress?
    var xcodeFirstLaunch: UUID?
    var inventoryProblem: String?
    var packageAttention: [UUID: String]?
    var guestUpdate: GuestUpdate.Phase?
    var guestUpdateFinishedAt: TimeInterval?
    var guestUpdateSession: GuestShutdown.Session?
    var startupUpdateFailure: String?
    var clockReading: ClockReading?
    var xcodeMCP: GuestXcodeMCP?
    var xcodeMCPObservedAt: TimeInterval?
    var xcodeMCPControl: String?
    var previousGuestSystem: VMGuestSystem?
    var guestSetupCompleted: Bool?
    var installerShare: InstallerShare?
    var additionalInstallerFiles: Bool?
    var startupWarning: String?
    var guestCommandSocket: String?
    var guestCommandReadiness: VMGuestCommandReadiness?
    var relay: VMRelayStatus?
    var privateSetupEndpoint: VMPrivateSetupEndpoint?
    var privateSetupEnded: Bool?
    var privateSetupError: String?
    var privateSetupWaiting: String?
    var privateSetupLeaseUntil: TimeInterval?
    #if DEBUG
        var clipboardProofPassed: Bool?
        var consoleVisible: Bool?
        var networkAttached: Bool?
        var connectivityProof: [GuestConnectivityProof]?
        var connectivityProofError: String?
    #endif

    func shutdownFailure(ignoringAttempt previous: UUID?) -> String? {
        if let previous, previous == shutdownID { return nil }
        return shutdownFailure
    }

    func attention(for vm: UUID) -> [VMAttention] {
        var requests: [VMAttention] = []
        let packages = guestIsConnected() ? packageAttention ?? [:] : [:]
        for (job, message) in packages.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            requests.append(
                .init(
                    id: .init(vm: vm, boot: id, workflow: job, reason: .installation),
                    message: message, actionable: true))
        }
        if let installer, installer.phase == .attention, installer.preparingXcode != true, guestIsConnected() {
            requests.append(
                .init(
                    id: .init(vm: vm, boot: id, workflow: installer.request, reason: .installation),
                    message: installer.approvalTool == nil ? "Continue the installation in Guest." : installer.title,
                    actionable: true))
        }
        if let xcodeFirstLaunch, guestIsConnected() {
            requests.append(
                .init(
                    id: .init(vm: vm, boot: id, workflow: xcodeFirstLaunch, reason: .installation),
                    message: "Open Xcode in Guest to finish setup.", actionable: true))
        }
        if let reading = liveComputerName(), let target = reading.attempted, !reading.matches(target),
            let session = shutdownSession
        {
            requests.append(
                .init(
                    id: .init(vm: vm, boot: id, workflow: session.app, reason: .names),
                    message: "Guest names differ. Choose Apply Names in AgentVM-Guest.", actionable: true))
        }
        if unattendedUse == .configured, let settings = liveSessionSettings(),
            computerName?.keepsCurrent(lockReview, settings: settings) != true,
            settings.unattendedReadiness != true, let session = shutdownSession
        {
            let message: String
            if settings.automaticLogin != .thisUser {
                message = "Review Automatic Login and Lock Screen Password in AgentVM-Guest."
            } else if settings.idleLockPassword == .unavailable {
                message = "Lock Screen Password unavailable. Check System Settings → Lock Screen in Guest."
            } else {
                message =
                    "Lock Screen Password: expected Never, now \(settings.idleLockPassword.text). "
                    + "Wake may require a password. Open System Settings → Lock Screen in Guest."
            }
            requests.append(
                .init(
                    id: .init(vm: vm, boot: id, workflow: session.app, reason: .unattendedUse),
                    message: message, actionable: true))
        }
        if let shutdownID, let shutdownHint, shutdown == .waiting || shutdown == .forceAvailable {
            requests.append(
                .init(
                    id: .init(vm: vm, boot: id, workflow: shutdownID, reason: .shutdown),
                    message: shutdownHint, actionable: shutdown == .forceAvailable))
        }
        return requests
    }

    func guestIsConnected(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard let lastGuestContact else { return false }
        return (0...GuestStatusWire.leaseDuration).contains(uptime - lastGuestContact)
    }

    mutating func observeClock(_ contact: GuestStatusWire.Contact, at uptime: TimeInterval) {
        if !guestIsConnected(at: uptime) { clockReading = nil }
        guard contact.checkedSystem else { return }
        guard let guestBoot = contact.shutdownSession?.guestBoot, let offset = contact.clockOffset,
            abs(offset) >= 300
        else {
            clockReading = nil
            return
        }
        let confirmed =
            clockReading.map {
                $0.guestBoot == guestBoot && (0...20).contains(uptime - $0.observedAt)
                    && ($0.minutes < 0) == (offset < 0)
            } ?? false
        clockReading = ClockReading(
            guestBoot: guestBoot, observedAt: uptime, minutes: Int((offset / 60).rounded()), confirmed: confirmed)
    }

    func clockHint(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> String? {
        guard shutdown == nil, guestIsConnected(at: uptime), let reading = clockReading, reading.confirmed,
            (0...20).contains(uptime - reading.observedAt)
        else { return nil }
        let direction = reading.minutes < 0 ? "behind" : "ahead of"
        return "Guest clock is about \(reading.minutes.magnitude) minutes \(direction) this Mac. "
            + "Check Date & Time in the guest."
    }

    func liveXcodeMCP(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> GuestXcodeMCP? {
        guard shutdown == nil, guestIsConnected(at: uptime), let observed = xcodeMCPObservedAt,
            (0...20).contains(uptime - observed), let xcodeMCP, xcodeMCP.isValid
        else { return nil }
        return xcodeMCP
    }

    func project(for folder: VMSharedFolder) -> GuestWorkspace.Project? {
        guard var project = folder.project else { return nil }
        project.connection = mountIDs?[folder.id]
        return project
    }

    func mountName(for folder: VMSharedFolder) -> String {
        project(for: folder)?.mountName ?? folder.name
    }

    func liveProjects(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> GuestWorkspace.Report? {
        guard let workspace, let projectReport, let projectReportTime, (0...10).contains(uptime - projectReportTime),
            shutdown == nil, guestIsConnected(at: uptime), workspace.boot == id, workspace.session == shutdownSession,
            projectReport.matches(workspace)
        else { return nil }
        return projectReport
    }

    func liveGuestBuild(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> GuestBuild.Report? {
        guard shutdown == nil, guestIsConnected(at: uptime), let observed = guestBuildObservedAt,
            (0...20).contains(uptime - observed), let guestBuild, guestBuild.isValid,
            guestBuild.session == shutdownSession
        else { return nil }
        return guestBuild
    }

    func liveSessionSettings(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> GuestSessionSettings? {
        guard liveGuestBuild(at: uptime) != nil, let sessionSettings, sessionSettings.isValid else { return nil }
        return sessionSettings
    }

    func liveComputerName(
        at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> GuestComputerName.Reading? {
        guard liveGuestBuild(at: uptime) != nil, let computerName, computerName.isValid else { return nil }
        return computerName
    }

    func waitingForFirstGuest(at uptime: TimeInterval) -> Bool {
        guard let deadline = waitingForFirstGuestUntil, lastGuestContact == nil, startupUpdateFailure == nil,
            startupWarning == nil, shutdown == nil
        else { return false }
        return (0...45).contains(deadline - uptime)
    }

    var guestStatus: String {
        if waitingForFirstGuest(at: ProcessInfo.processInfo.systemUptime) { return "Connecting…" }
        guard guestIsConnected() else { return "Disconnected" }
        guard let report = liveGuestBuild() else { return "Connected · Version unavailable" }
        return "Connected · \(report.installed.label)"
    }

    func installerReport(matching selected: VMBoot) -> GuestBuild.Report? {
        guard id == selected.id, let report = liveGuestBuild(), report.supportsInstallers == true,
            report.session == selected.guestBuild?.session
        else { return nil }
        return report
    }

    var guestGuidance: String? { guestGuidance(at: ProcessInfo.processInfo.systemUptime) }

    func guestGuidance(at uptime: TimeInterval) -> String? {
        guard shutdown == nil else { return nil }
        if guestUpdate == .launching { return "Updating AgentVM-Guest…" }
        if guestUpdate == .reconnecting { return "Waiting for AgentVM-Guest to reconnect…" }
        if waitingForFirstGuest(at: uptime) { return "Waiting for AgentVM-Guest to connect…" }
        if !guestIsConnected(at: uptime) { return "Open Console, sign in if needed and open AgentVM-Guest." }
        let report = liveGuestBuild(at: uptime)
        if report == nil, let deadline = waitingForFirstBuildUntil, (0...5).contains(deadline - uptime),
            startupWarning == nil, startupUpdateFailure == nil
        {
            return "Waiting for AgentVM-Guest version information…"
        }
        if pendingInstallerJob != nil, report?.matchesInstallerBuild == false {
            if canUpdateGuest(at: uptime) {
                return "Installation is waiting for a matching signed build. Choose Update Guest… in Manager."
            }
            return "Installation is waiting for a matching signed build. Check AgentVM Setup in Console."
        }
        if let finished = guestUpdateFinishedAt, (0...30).contains(uptime - finished),
            let report, report.session == guestUpdateSession
        {
            if guestUpdate == .updated { return "AgentVM-Guest updated and reconnected." }
            if guestUpdate == .unconfirmed {
                return "Couldn’t confirm the update. Open Console to check AgentVM-Guest."
            }
        }
        let manual = "Open AgentVM-Guest from My Shared Files → AgentVM Setup and choose Replace & Connect if offered."
        guard let report, let offered = report.offered else {
            return "To check for updates, open Console. " + manual
        }
        if report.installed.needsUpdate(from: offered) {
            if canUpdateGuest(at: uptime) {
                return "A different Guest build is available. Choose Update Guest… in Manager."
            }
            return "A different Guest build is available. " + manual
        }
        if guestCommandReadiness == .unsupported {
            return "Check AgentVM-Guest in the console, then restart with Guest Commands enabled."
        }
        return nil
    }

    var canUpdateGuest: Bool { canUpdateGuest(at: ProcessInfo.processInfo.systemUptime) }

    mutating func recordGuestUpdate(_ phase: GuestUpdate.Phase, at uptime: TimeInterval) {
        guestUpdate = phase
        startupUpdateFailure = nil
        guestUpdateFinishedAt = phase.pending ? nil : uptime
        guestUpdateSession = guestBuild?.session
    }

    private func canUpdateGuest(at uptime: TimeInterval) -> Bool {
        guard guestUpdateControl != nil, guestUpdate?.pending != true, let report = liveGuestBuild(at: uptime)
        else { return false }
        return report.needsUpdate(installerJob: pendingInstallerJob)
    }

    func updateRequest(for report: GuestBuild.Report) -> GuestUpdate.Request? {
        guard let offered = report.offered, report.needsUpdate(installerJob: pendingInstallerJob) else { return nil }
        return .init(
            id: UUID(), hostBoot: id, session: report.session, installed: report.installed.identity,
            offered: offered.identity,
            installerJob: report.installed.needsUpdate(from: offered) ? nil : pendingInstallerJob)
    }

    func hasVerifiedGuestSetup(_ journal: VMGuestSetupJournal?) -> Bool {
        privateSetupEnded == true && journal?.provesCompletion == true && journal?.coldBootID == id
    }
}

struct GuestStartupCheck {
    private var remainingSamples = 4

    mutating func isComplete(_ report: GuestBuild.Report?) -> Bool {
        // Early contacts can precede the setup mount or time out during signature verification.
        // Legacy Guests never report a build, so keep this wait bounded.
        remainingSamples -= 1
        return report?.offered != nil || remainingSamples <= 0
    }
}

struct VMRuntime {
    enum Request: String {
        case console, stop, forceStop, detachPrivateSetup
        #if DEBUG
            case clipboardProof, connectivityProof
            case detachRelayProofNetwork, attachRelayProofNetwork
        #endif
    }

    let library: VMLibrary
    let record: VMRecord

    var directory: URL { library.instance(record.id) }
    var lock: URL { directory.appending(path: "runner.lock") }
    var stateLock: URL { directory.appending(path: "runner-state.lock") }
    var statusFile: URL { directory.appending(path: "boot.json") }
    var logFile: URL { directory.appending(path: "startup.log") }
    var guestSetupReceipt: URL { directory.appending(path: "guest-setup-complete") }

    func session(_ id: UUID) -> URL {
        directory.appending(path: "boot-\(id.uuidString)", directoryHint: .isDirectory)
    }

    func status(atUptime uptime: TimeInterval? = nil) -> VMBoot? {
        guard let snapshotLock = try? VMFileLock(at: stateLock, wait: true) else { return nil }
        defer { snapshotLock.release() }
        guard VMFileLock.isHeld(at: lock) else { return nil }
        guard var boot = try? library.read(VMBoot.self, from: statusFile),
            VMFileLock.isHeld(at: session(boot.id).appending(path: "session.lock"))
        else { return nil }
        let observedUptime = uptime ?? ProcessInfo.processInfo.systemUptime
        if !boot.guestIsConnected(at: observedUptime) { boot.lastGuestContact = nil }
        return boot
    }

    func request(_ request: Request, boot: VMBoot) throws {
        guard VMFileLock.isHeld(at: session(boot.id).appending(path: "session.lock")) else {
            throw AgentVMError("This VM session has ended.")
        }
        try Data().write(to: session(boot.id).appending(path: request.rawValue), options: .atomic)
    }

    func stopWaiting(_ id: VMAttention.ID) throws {
        guard id.reason == .shutdown, let boot = status(),
            boot.attention(for: record.id).contains(where: { $0.id == id })
        else {
            throw AgentVMError("This shutdown request has ended.")
        }
        try Data().write(to: stopWaitingFile(id), options: .atomic)
    }

    func stopWaitingFile(_ id: VMAttention.ID) -> URL {
        session(id.boot).appending(path: "stop-waiting-\(id.workflow)")
    }

    func approveGuestUpdate(_ boot: VMBoot) async throws {
        guard let current = status(), current.id == boot.id, current.canUpdateGuest,
            let path = current.guestUpdateControl, let report = current.liveGuestBuild(),
            report == boot.guestBuild, current.guestCommandReadiness == boot.guestCommandReadiness,
            let request = current.updateRequest(for: report)
        else { throw AgentVMError("Check the current Guest build and try again.") }
        let approval = VMGuestUpdateController.Approval(vm: record.id, action: .update(request))
        try await sendGuestAction(approval, path: path)
    }

    var installationQueue: VMInstallationQueueStore { .init(library: library, vm: record.id) }

    struct ScheduledInstallation {
        let edit: GuestInstallationQueue.Edit
        let revision: UUID
        let shutDownWhenFinished: Bool

        func validate(connected: Bool, guestCommands: Bool) throws {
            if edit.addsOnlineTool && !connected {
                throw AgentVMError("Choose a connected start or queue the installation for later.")
            }
            if shutDownWhenFinished && guestCommands {
                throw AgentVMError("Disable Guest Commands for this start to shut down automatically.")
            }
        }
    }

    private func checkScheduling() throws {
        guard canUseInstallationQueue() else {
            throw AgentVMError("Finish VM setup and maintenance before scheduling installations.")
        }
    }

    func canUseInstallationQueue() -> Bool {
        guard record.temporaryClone != true, record.allowsInstallerMedia, record.supportsAgentVMGuest,
            (try? startRequirement()) == .normal, (try? requireGuestSetupComplete()) != nil
        else { return false }
        return record.copyCodexOnUpgrade != true
            || VMCodexMigration(library: library, replacement: record).allowsGuestCommands
    }

    func editStoppedQueue(_ edit: GuestInstallationQueue.Edit, revision: UUID) throws {
        let leases = try lockStoppedRecord(busy: "This VM is running. Reopen its installation queue.")
        defer { for lease in leases.reversed() { lease.release() } }
        try checkScheduling()
        try installationQueue.update { try $0.edit(edit, revision: revision) }
    }

    func searchHomebrew(_ query: String, refresh: Bool, boot: VMBoot) async throws -> (GuestHomebrewSearch, Bool) {
        guard let report = status()?.installerReport(matching: boot), report.supportsHomebrewSearch == true else {
            throw AgentVMError("Choose Update Guest… in Manager to search Homebrew.")
        }
        let result = await VMHomebrewCatalog(library: library).search(query, refresh: refresh)
        guard let current = status(), current.installerReport(matching: boot)?.session == report.session else {
            throw AgentVMError("The Guest session changed. Reopen Install Package.")
        }
        return (result, current.networkConnected)
    }

    func editQueue(_ edit: GuestInstallationQueue.Edit, revision: UUID, boot: VMBoot) async throws {
        guard let current = status(), let path = current.guestUpdateControl,
            let report = current.installerReport(matching: boot), report.supportsQueue == true
        else { throw AgentVMError("Reconnect a compatible Guest to change the installation queue.") }
        guard !edit.addsPackage || report.supportsPackages == true else {
            throw AgentVMError("Update Guest to install packages.")
        }
        guard !edit.addsOnlineTool || report.supportsOnlineTools == true else {
            throw AgentVMError("Update Guest to install tools online.")
        }
        let action = VMGuestUpdateController.Approval.Action.editQueue(
            boot: boot.id, session: report.session, edit: edit, revision: revision)
        try await sendGuestAction(.init(vm: record.id, action: action), path: path)
    }

    func install(_ item: GuestInstallerItem, boot: VMBoot) async throws {
        guard let current = status(), let path = current.guestUpdateControl,
            let report = current.installerReport(matching: boot)
        else { throw AgentVMError("Reconnect the selected Guest and try again.") }
        guard report.supportsQueue == true else { throw AgentVMError("Update Guest to install software.") }
        let revision = try installationQueue.read().revision
        let action = VMGuestUpdateController.Approval.Action.editQueue(
            boot: boot.id, session: report.session, edit: .install(item), revision: revision)
        try await sendGuestAction(.init(vm: record.id, action: action), path: path)
    }

    func refreshInventory(boot: VMBoot, check: UUID? = nil) async throws {
        guard let current = status(), current.id == boot.id, let path = current.guestUpdateControl,
            let report = current.liveGuestBuild(), report.supportsInstallers == true,
            report.session == boot.guestBuild?.session
        else { throw AgentVMError("Reconnect the selected Guest and try again.") }
        let action = VMGuestUpdateController.Approval.Action.inventory(
            boot: boot.id, session: report.session, check: check)
        try await sendGuestAction(.init(vm: record.id, action: action), path: path)
    }

    func enqueueUpdates(
        _ updates: [GuestSoftwareUpdate], check: GuestSoftwareInventory.Check, revision: UUID, boot: VMBoot
    ) async throws {
        guard let current = status(), let path = current.guestUpdateControl,
            current.installerReport(matching: boot)?.session == check.session
        else { throw AgentVMError("Guest changed. Check for updates again.") }
        let action = VMGuestUpdateController.Approval.Action.updates(
            boot: boot.id, session: check.session, check: check.id, revision: revision, updates: updates)
        try await sendGuestAction(.init(vm: record.id, action: action), path: path)
    }

    private func sendGuestAction(_ approval: VMGuestUpdateController.Approval, path: String) async throws {
        let accepted = try await GuestSocketIO.perform {
            Result {
                let deadline = ContinuousClock.now + .seconds(3)
                let peer = try VMGuestCommandLocal.connectPeer(
                    path: path, endpoint: VMGuestUpdateController.endpoint, deadline: deadline)
                defer { close(peer) }
                return GuestSocketIO.writeMessage(approval, on: peer, deadline: deadline)
                    && GuestSocketIO.readMessage(Bool.self, on: peer, deadline: deadline) == true
            }
        }.get()
        guard accepted else {
            throw AgentVMError("Check Guest status and finish any active work before continuing.")
        }
    }

    func waitForCleanShutdown(
        bootID: UUID, ignoringAttempt previous: UUID? = nil, timeout: Duration = .seconds(90)
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while .now < deadline {
            if let active = status() {
                guard active.id == bootID else { throw AgentVMError("The VM restarted during shutdown.") }
                if let failure = active.shutdownFailure(ignoringAttempt: previous) {
                    throw AgentVMError(failure)
                }
            } else if !VMFileLock.isHeld(at: lock) {
                guard hasCleanShutdown(bootID: bootID), !VMFileLock.isHeld(at: lock) else {
                    throw AgentVMError("Could not verify a clean shutdown for the selected boot.")
                }
                return
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw AgentVMError(
            status()?.shutdownHint ?? "Timed out waiting for clean shutdown. Check vm status or open the console.")
    }

    func setNetworkOnStart(_ connected: Bool) throws {
        guard record.temporaryTest != true else {
            throw AgentVMError("Base Test Runs always start with networking disconnected.")
        }
        try updateStoppedRecord(busy: "Shut down this VM before changing its startup network.") {
            var updated = record
            updated.networkOnStart = connected
            try library.write(updated, to: directory.appending(path: "vm.json"))
        }
    }

    func setGuestCommandsOnStart(_ enabled: Bool) throws {
        guard record.isCloneSource, record.supportsAgentVMGuest else {
            throw AgentVMError("Guest commands require an ordinary VM with macOS 15 or later.")
        }
        try updateStoppedRecord(busy: "Shut down this VM before changing guest command access.") {
            var updated = record
            updated.guestCommandsOnStart = enabled ? true : nil
            try library.write(updated, to: directory.appending(path: "vm.json"))
        }
    }

    func setAutomaticGuestUpdates(_ enabled: Bool) throws {
        guard record.isCloneSource, record.supportsAgentVMGuest else {
            throw AgentVMError("Guest updates require an ordinary VM with macOS 15 or later.")
        }
        try updateStoppedRecord(busy: "Shut down this VM before changing automatic Guest updates.") {
            var updated = record
            updated.automaticGuestUpdates = enabled ? nil : false
            try library.write(updated, to: directory.appending(path: "vm.json"))
        }
    }

    func rename(_ enteredName: String) throws {
        guard record.temporaryTest != true else { throw AgentVMError("Temporary test VMs cannot be renamed.") }
        let name = try VMCreation.validatedName(enteredName, requiresName: true)
        try updateStoppedRecord(busy: "Shut down this VM before renaming it.") {
            let publish = try VMFileLock(at: library.root.appending(path: "publish.lock"), wait: true)
            defer { publish.release() }
            guard !VMFileLock.isHeld(at: library.attemptLock(record.id)) else {
                throw AgentVMError("Wait for the restore to finish before renaming this VM.")
            }
            try library.checkNameAvailability(name, excluding: record.id)
            var updated = record
            updated.name = name
            try library.write(updated, to: directory.appending(path: "vm.json"))
        }
    }

    @MainActor
    func updateResources(cpuCount: Int, memoryGiB: Int) throws {
        try updateEditableSettings { updated in
            let minimum = try record.resourceMinimum()
            try VMResourceBounds.host(minimum: minimum).validate(cpu: cpuCount, memory: memoryGiB)
            updated.cpuCount = cpuCount
            updated.memoryGiB = memoryGiB
            updated.minimumResources = minimum
        }
    }

    func updateSharedFolders(
        _ folders: [VMSharedFolder], replacing original: [VMSharedFolder], rememberAccess: Bool? = nil
    ) throws {
        try updateEditableSettings(lockCatalog: true) { updated in
            guard (updated.sharedFolders ?? []) == original else {
                throw AgentVMError("Shared folders changed elsewhere. Cancel this draft to see the saved folders.")
            }
            updated.sharedFolders = try VMSharedFolder.validated(
                folders, supported: record.supportsSharedFolders, library: library)
            if let rememberAccess { updated.lastInteractiveShareReadOnly = rememberAccess }
        }
    }

    private func updateEditableSettings(lockCatalog: Bool = false, _ update: (inout VMRecord) throws -> Void) throws {
        guard record.isCloneSource else { throw AgentVMError("Settings are available for ordinary VMs.") }
        try updateStoppedRecord(busy: "Shut down this VM before editing its settings.") {
            let catalog = try lockCatalog ? VMFileLock(at: library.root.appending(path: "publish.lock")) : nil
            defer { catalog?.release() }
            try requireGuestSetupComplete()
            var updated = record
            try update(&updated)
            try library.write(updated, to: directory.appending(path: "vm.json"))
        }
    }

    func sharedFoldersAtStartup(privateSetup: Bool) -> [VMSharedFolder] {
        guard !privateSetup, record.temporaryTest != true, record.supportsSharedFolders else { return [] }
        return record.sharedFolders ?? []
    }

    private func updateStoppedRecord(busy: String, update: () throws -> Void) throws {
        let leases = try lockStoppedRecord(busy: busy)
        defer { for lease in leases.reversed() { lease.release() } }
        try update()
    }

    func lockStoppedRecord(busy: String) throws -> [VMFileLock] {
        try library.requireOwnedDirectory(directory)
        let setup = try VMFileLock(at: privateSetupLock)
        let launch = try VMFileLock(at: directory.appending(path: "launch.lock"))
        guard !VMFileLock.isHeld(at: lock) else {
            throw AgentVMError(busy)
        }
        let runner = try VMFileLock(at: lock)
        try requireCurrentRecord()
        return [setup, launch, runner]
    }

    private func requireCurrentRecord() throws {
        guard try library.read(VMRecord.self, from: directory.appending(path: "vm.json")) == record else {
            throw AgentVMError("This VM’s settings changed. Select it again to continue.")
        }
    }

    @MainActor
    @discardableResult
    func start(
        showConsole: Bool, offline: Bool? = nil, password: String? = nil, bootID: UUID = UUID(),
        installers: VMInstallerSelection? = nil, resumeSetupPlan: Bool = false,
        guestCommands: Bool? = nil, requiresGuestCommands: Bool = false, skipGuestUpdate: Bool = false,
        scheduled: ScheduledInstallation? = nil
    ) async throws -> VMBoot {
        let launchLock = try VMFileLock(at: directory.appending(path: "launch.lock"))
        defer { launchLock.release() }
        try requireCurrentRecord()
        try checkPrivateSetupBoot(nil, bootID: bootID, provisioning: nil)
        if let running = status() {
            guard scheduled == nil else { throw AgentVMError("This VM is already running. Reopen its queue.") }
            guard !skipGuestUpdate else { throw AgentVMError("Use --no-guest-update when starting a stopped VM.") }
            guard password == nil, installers == nil else { throw AgentVMError("This VM is already running.") }
            guard offline != true || !running.networkConnected else {
                throw AgentVMError("Shut down the running VM before starting it without networking.")
            }
            if guestCommands != nil {
                throw AgentVMError("Shut down this VM before changing its guest command access for a start.")
            }
            if requiresGuestCommands, running.guestCommandSocket == nil {
                throw AgentVMError("Guest commands are disabled for this run. Restart with --allow-exec.")
            }
            if showConsole { try request(.console, boot: running) }
            return running
        }
        guard !VMFileLock.isHeld(at: lock) else {
            throw AgentVMError("The VM is starting or stopping. Try again in a moment.")
        }
        let provisioning = password.map { VMGuestProvisioning(password: $0) }
        let wantsCommands = guestCommands ?? record.allowsGuestCommandsOnStart
        if requiresGuestCommands, !wantsCommands {
            throw AgentVMError("Enable guest commands for this start with --allow-exec.")
        }
        let grantsCommands = wantsCommands && provisioning == nil && installers == nil && canStartGuestCommands()
        if !grantsCommands, guestCommands == true || requiresGuestCommands {
            throw AgentVMError("Finish guest setup or maintenance before starting with guest commands.")
        }
        try checkGuestAccountInput(provisioning)
        let networkConnected = !(offline ?? !record.connectsNetworkOnStart)
        let toolsRun: VMDeveloperToolsRun.Staged?
        if let installers {
            toolsRun = try await stageInstallers(
                installers, bootID: bootID, requirement: provisioning == nil ? .normal : .guestPassword)
        } else if resumeSetupPlan {
            toolsRun = try await stageSavedSetup(
                bootID: bootID, requirement: provisioning == nil ? .normal : .guestPassword)
        } else {
            toolsRun = nil
        }
        var process: Process?
        if let scheduled {
            try checkScheduling()
            guard provisioning == nil, toolsRun == nil else {
                throw AgentVMError("Finish initial setup before starting the queued installation.")
            }
            try scheduled.validate(connected: networkConnected, guestCommands: grantsCommands)
            try installationQueue.update {
                try $0.schedule(
                    scheduled.edit, revision: scheduled.revision,
                    shutdownBoot: scheduled.shutDownWhenFinished ? bootID : nil)
            }
        }
        do {
            try Task.checkCancellation()
            let runner = try spawn(
                bootID: bootID, showConsole: showConsole, offline: offline, provisioning: provisioning,
                developerTools: toolsRun != nil,
                guestCommands: grantsCommands && toolsRun == nil, skipGuestUpdate: skipGuestUpdate)
            process = runner
            return try await waitForBoot(runner, id: bootID)
        } catch {
            if scheduled != nil {
                try? installationQueue.update { $0.disarmShutdown(boot: bootID) }
                throw AgentVMError("The job remains queued. Could not start the VM. \(error.localizedDescription)")
            }
            if process?.isRunning != true, let toolsRun {
                try? toolsRun.remove()
            }
            throw error
        }
    }

    func canStartGuestCommands() -> Bool {
        guard record.isCloneSource, record.supportsAgentVMGuest, (try? startRequirement()) == .normal,
            (try? requireGuestSetupComplete()) != nil
        else { return false }
        if record.setupPlan != nil, (try? setupSnapshot(boot: nil).isComplete) != true { return false }
        return record.copyCodexOnUpgrade != true
            || VMCodexMigration(library: library, replacement: record).allowsGuestCommands
    }

    func canVerifyAdministrator() -> Bool {
        if record.refreshSourceRevisionID == nil { return canStartGuestCommands() }
        return record.temporaryTest != true && record.supportsAgentVMGuest
            && (try? startRequirement()) == .normal && (try? requireGuestSetupComplete()) != nil
    }

    @MainActor
    func stageInstallers(
        _ installers: VMInstallerSelection, bootID: UUID, requirement: VMStartRequirement
    ) async throws -> VMDeveloperToolsRun.Staged {
        try checkInstallerStartup(requirement: requirement)
        try installers.validate(guestMajor: guestVersion?.major ?? 0, sharedFolders: record.sharedFolders ?? [])
        let run = VMDeveloperToolsRun(runtime: self, id: bootID)
        let preparation = Task.detached(priority: .userInitiated) {
            try run.prepare(additionalFiles: installers.additionalFiles)
        }
        let identity = try await withTaskCancellationHandler {
            try await preparation.value
        } onCancel: {
            preparation.cancel()
        }
        return .init(run: run, identity: identity)
    }

    func checkInstallerStartup(requirement: VMStartRequirement) throws {
        guard record.allowsInstallerMedia, try startRequirement() == requirement else {
            throw AgentVMError("The VM’s guest setup state changed before the installer share could be prepared.")
        }
        try VMInstallerSelection.checkGuestSupport(guestVersion?.major ?? 0, automated: false)
        try VMSharedFolder.requireInstallerShareNameAvailable(in: record.sharedFolders ?? [])
        if requirement != .verifyGuestSetup { try requireGuestSetupComplete() }
    }

    @MainActor
    func spawn(
        bootID: UUID, showConsole: Bool, offline: Bool? = nil, provisioning: VMGuestProvisioning? = nil,
        privateNetworkProof: VMPrivateSetupProof? = nil, developerTools: Bool = false,
        guestCommands: Bool = false, skipGuestUpdate: Bool = false
    ) throws -> Process {
        guard let executable = Bundle.main.executableURL else {
            throw AgentVMError("Could not locate the AgentVM executable.")
        }
        let process = Process()
        process.executableURL = executable
        let startsOffline =
            privateNetworkProof != nil || record.temporaryTest == true
            || (offline ?? !record.connectsNetworkOnStart)
        process.arguments = [
            "--run-vm", library.root.path, record.id.uuidString, bootID.uuidString,
            showConsole ? "console" : "hidden", startsOffline ? "offline" : "online",
        ]
        if let privateNetworkProof { process.arguments?.append(privateNetworkProof.rawValue) }
        if developerTools { process.arguments?.append("additional-files") }
        if guestCommands { process.arguments?.append("guest-commands") }
        if skipGuestUpdate { process.arguments?.append("no-guest-update") }
        try Data().write(to: logFile, options: .atomic)
        let log = try FileHandle(forWritingTo: logFile)
        defer { try? log.close() }
        let payload: Data?
        if let provisioning {
            process.arguments?.append("provision")
            payload = try JSONEncoder().encode(provisioning)
        } else {
            payload = nil
        }
        let input = payload.map { _ in Pipe() }
        if let input, let payload {
            guard payload.count <= VMGuestProvisioning.maximumInputBytes else {
                throw AgentVMError("The guest account settings are too large.")
            }
            process.standardInput = input.fileHandleForReading
            try input.fileHandleForWriting.write(contentsOf: payload)
            try input.fileHandleForWriting.close()
        } else {
            process.standardInput = FileHandle.nullDevice
        }
        process.standardOutput = log
        process.standardError = log
        var environment = runnerEnvironment()
        #if DEBUG
            if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
                environment["AGENTVM_PROOF_RUNNER"] = "1"
            }
        #endif
        process.environment = environment
        defer { try? input?.fileHandleForReading.close() }
        try process.run()
        return process
    }

    @MainActor
    func waitForBoot(_ process: Process, id: UUID) async throws -> VMBoot {
        let deadline = ContinuousClock.now + .seconds(55)
        while process.isRunning, ContinuousClock.now < deadline {
            if let boot = status(), boot.id == id { return boot }
            try await Task.sleep(for: .milliseconds(100))
        }
        if process.isRunning {
            throw AgentVMError("The VM has not finished starting. Check its console or startup log.")
        }
        let diagnostic = try? String(contentsOf: logFile, encoding: .utf8)
        throw AgentVMError(
            diagnostic?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty ?? "The VM could not start.")
    }
}

func runnerEnvironment() -> [String: String] {
    ProcessInfo.processInfo.environment.filter { key, _ in
        !key.hasPrefix("XCTest") && key != "DYLD_INSERT_LIBRARIES"
    }
}

extension String {
    fileprivate var nonEmpty: String? { isEmpty ? nil : self }
}

@MainActor
final class VMRunner: NSObject, NSApplicationDelegate, VZVirtualMachineDelegate {
    private struct StartFailure: Error {
        let underlying: NSError
    }

    private let runtime: VMRuntime
    private var boot: VMBoot
    private var revealDeadline: ContinuousClock.Instant?
    private let showOnStart: Bool
    private let privateNetworkProof: VMPrivateSetupProof?
    private var provisioning: VMGuestProvisioning?
    private var window: NSWindow?
    private var consoleToolbar: VMConsoleToolbar?
    private var consolePlacement: VMConsolePlacement?
    private let consoleStatus = VMConsoleStatus()
    private var machine: VZVirtualMachine?
    private var lock: VMFileLock?
    private var temporaryCloneToRetire: VMLibraryTrash.Candidate?
    private var sessionLock: VMFileLock?
    private var guestStatus: GuestStatusListener?
    private var savedShares: [VMSharedFolder] = []
    private var guestUpdateController: VMGuestUpdateController?
    private var installerStorage: VMInstallerStorage?
    private var installerService: VMInstallerService?
    private var pendingUpdate: GuestUpdate.Request?
    private var updateDeadline: ContinuousClock.Instant?
    private lazy var offeredGuest = Bundle.main.resourceURL.flatMap {
        GuestBuild.signed(at: $0.appending(path: "AgentVM Setup/AgentVM-Guest.app"))
    }
    private var guestCommands: VMGuestCommandSocket?
    private var xcodeMCPController: VMGuestXcodeMCPController?
    private let startsGuestCommands: Bool
    private var checkStartupUpdate: Bool
    private var startupCheck = GuestStartupCheck()
    private var automaticUpdate = false
    private var passwordRequests: GuestPasswordRequestListener?
    private var administratorEnrollment: GuestAdministratorEnrollmentListener?
    private var administratorController: VMGuestAdministratorController?
    private var runningAdministratorTarget: VMAdministratorKeychain.Target?
    private let startsDeveloperTools: Bool
    private var developerToolsRun: VMDeveloperToolsRun?
    private var developerToolsIdentity: VMDeveloperToolsRun.MediaIdentity?
    private var developerToolsJob: GuestDeveloperToolsJob?
    private var codexMigration: VMCodexMigration.Job?
    private var codexMigrationConnectionDeadline: ContinuousClock.Instant?
    private var refreshRun: VMRefreshRun?
    private var work: Task<Void, Never>?
    private var clipboardWork: Task<Void, Never>?
    private lazy var savedRelay = VMSavedRelay(
        authorization: { [weak self] in try self?.runtime.relayAuthorization() },
        guest: { [weak self] in self?.relayGuest },
        commandRouteActive: { [weak self] in self?.guestCommands?.hasOpenAIRoute == true },
        guestHint: { [weak self] in self?.relayGuestHint ?? "" },
        start: { [weak self] permission, canStart, ready in
            guard let self else { throw CancellationError() }
            _ = try await VMGuestCodexClient.serve(
                in: runtime, boot: boot,
                startInvocation: { _ in
                    try await VMChatGPTCommand.savedRelayInvocation(registration: permission.registration)
                }, canStart: canStart
            ) { _ in ready() }
        }, publish: { [weak self] status in self?.setRelayStatus(status) })
    private var networkChange: Task<Void, Never>?
    private var forceStopWork: Task<Void, Never>?
    private var forceStopDeadline: ContinuousClock.Instant?
    private var desktopShutdown: GuestShutdown.Request?
    private var verifiedNever: GuestSessionSettings.Login?
    private var shutdownProbeDeadline: ContinuousClock.Instant?
    private var forceStopAttempted = false
    private var bootNetworkAttachment: VZNATNetworkDeviceAttachment?
    private var finishing = false
    private var privateSetupNetwork: VMPrivateSetupNetwork?
    private var privateSetupCandidate: VZVirtualMachine?
    private var privateSetupDeadline: ContinuousClock.Instant?
    private var privateSetupWatchdog: Task<Void, Never>?
    private var verifiedNetworkAvailable = false
    private(set) var exitCode: Int32 = EXIT_FAILURE

    init(
        runtime: VMRuntime, bootID: UUID, showOnStart: Bool, connected: Bool, provisioning: VMGuestProvisioning?,
        privateNetworkProof: VMPrivateSetupProof?, developerTools: Bool = false,
        startsGuestCommands: Bool = false, skipGuestUpdate: Bool = false
    ) {
        self.runtime = runtime
        boot = VMBoot(id: bootID, networkConnected: connected && runtime.record.temporaryTest != true)
        boot.unattendedUse = try? runtime.unattendedChoice()
        if boot.unattendedUse == .configured, let login = runtime.record.verifiedNever {
            boot.lockReview = .init(vm: runtime.record.id, login: login)
        }
        self.showOnStart = showOnStart
        self.provisioning = provisioning
        self.privateNetworkProof = privateNetworkProof
        startsDeveloperTools = developerTools
        self.startsGuestCommands = startsGuestCommands
        checkStartupUpdate =
            !skipGuestUpdate && runtime.record.automaticGuestUpdates != false
            && provisioning == nil && privateNetworkProof == nil
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        work = Task {
            do {
                try await run()
            } catch {
                FileHandle.standardError.write(Data("\(error as NSError)\n".utf8))
                finish(exitCode: EXIT_FAILURE)
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard machine?.canRequestStop == true else { return lock == nil ? .terminateNow : .terminateCancel }
        requestStop()
        return .terminateCancel
    }

    nonisolated func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        let stopped = ObjectIdentifier(virtualMachine)
        Task { @MainActor in
            guard machine.map(ObjectIdentifier.init) == stopped else { return }
            finish(exitCode: EXIT_SUCCESS, cleanShutdown: machine?.state == .stopped)
        }
    }

    nonisolated func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: any Error) {
        let stopped = ObjectIdentifier(virtualMachine)
        FileHandle.standardError.write(Data("\(error as NSError)\n".utf8))
        Task { @MainActor in
            guard machine.map(ObjectIdentifier.init) == stopped else { return }
            finish(exitCode: EXIT_FAILURE)
        }
    }

    nonisolated func virtualMachine(
        _ virtualMachine: VZVirtualMachine, networkDevice: VZNetworkDevice,
        attachmentWasDisconnectedWithError error: any Error
    ) {
        let vmID = ObjectIdentifier(virtualMachine)
        let deviceID = ObjectIdentifier(networkDevice)
        let message = error.localizedDescription
        Task { @MainActor in
            guard machine.map(ObjectIdentifier.init) == vmID, let device = machine?.networkDevices.first,
                ObjectIdentifier(device) == deviceID, isOrdinarySession,
                bootNetworkAttachment != nil, device.attachment == nil, !finishing
            else { return }
            consoleStatus.networkHint = "The VM network disconnected. \(message)"
            updateNetworkState(device, busy: networkChange != nil)
        }
    }

    private func run() async throws {
        try acquireRuntime()
        if startsDeveloperTools {
            let run = VMDeveloperToolsRun(runtime: runtime, id: boot.id)
            try runtime.library.requireOwnedDirectory(run.directory)
            developerToolsIdentity = try run.mediaIdentity()
            developerToolsRun = run
            let manifest = try GuestDeveloperToolsJob.read(from: run.directory, id: boot.id)
            let job = manifest.job
            let ordinary: VMStartRequirement = provisioning == nil ? .normal : .guestPassword
            let requirement = privateNetworkProof == .verify ? .verifyGuestSetup : ordinary
            try runtime.checkInstallerStartup(requirement: requirement)
            guard job.isAdditionalFilesOnly else {
                throw AgentVMError("Use Install Software to queue installations.")
            }
            developerToolsJob = job
        }
        refreshRun = try runtime.startRefreshRun(bootID: boot.id, installers: developerToolsJob)
        try FileManager.default.createDirectory(at: runtime.session(boot.id), withIntermediateDirectories: false)
        sessionLock = try VMFileLock(at: runtime.session(boot.id).appending(path: "session.lock"))
        if let proof = privateNetworkProof { try preparePrivateNetworkProof(proof) }
        defer {
            privateSetupWatchdog?.cancel()
            if privateNetworkProof != nil, boot.privateSetupEnded != true { detachPrivateProofNetwork() }
        }
        let vm = try await startVirtualMachine()
        savedShares = runtime.sharedFoldersAtStartup(privateSetup: privateNetworkProof != nil)
        boot.activeShares = savedShares
        guard vm.state == .running else { throw AgentVMError("The VM stopped before it became ready.") }
        machine = vm
        vm.delegate = self
        if privateNetworkProof == nil {
            if let job = developerToolsJob { didAttachInstallers(job) }
            bootNetworkAttachment = vm.networkDevices.first?.attachment as? VZNATNetworkDeviceAttachment
            boot.networkConnected = bootNetworkAttachment != nil
        } else if developerToolsJob != nil {
            boot.installerShare = .pending
        }
        let firstStartup = provisioning != nil && runtime.record.guestAccount != nil
        if firstStartup {
            do {
                try runtime.recordFirstStartup(bootID: boot.id)
            } catch {
                boot.startupWarning = "The first startup record could not be saved. Keep the original guest password."
                NSLog("%@", boot.startupWarning ?? "")
            }
        }
        provisioning = nil
        boot.guestSetupCompleted = FileManager.default.fileExists(atPath: runtime.guestSetupReceipt.path)
        if let device = vm.socketDevices.first as? VZVirtioSocketDevice {
            if startsGuestCommands, runtime.canStartGuestCommands(),
                privateNetworkProof == nil, developerToolsJob == nil
            {
                do {
                    let commands = try VMGuestCommandSocket(device: device, vm: runtime.record.id, boot: boot.id) {
                        [weak self] in
                        guard let self else { return false }
                        return !finishing && boot.shutdown == nil && codexMigration == nil && machine?.state == .running
                    }
                    commands.canOpenAIRoute = { [weak self] in
                        guard let self else { return false }
                        return isOrdinarySession && privateNetworkProof == nil && developerToolsJob == nil
                    }
                    #if DEBUG
                        if privateNetworkProof == nil, AgentVMEntry.permitsOpenAIRouteProof(in: runtime.library) {
                            commands.canOpenAIRouteProof = { [weak self] in
                                self?.machine?.networkDevices.allSatisfy { $0.attachment == nil } == true
                            }
                        }
                    #endif
                    guestCommands = commands
                    boot.guestCommandSocket = commands.path
                    boot.guestCommandReadiness = commands.readiness
                } catch {
                    boot.startupWarning = error.localizedDescription
                }
            }
            listenForPasswordRequests(on: device)
            listenForAdministratorVerification(on: device)
            listenForAdministratorEnrollment(on: device)
            if relayAvailable, refreshRun == nil, codexMigration == nil {
                xcodeMCPController = try? VMGuestXcodeMCPController(
                    runtime: runtime, device: device,
                    current: { [weak self] in
                        guard let self, !finishing, relayAvailable, machine?.state == .running,
                            boot.shutdown == nil, refreshRun == nil, codexMigration == nil
                        else { return nil }
                        return boot
                    },
                    update: { [weak self] status in
                        guard let self else { return }
                        boot.xcodeMCP = status
                        boot.xcodeMCPObservedAt = status == nil ? nil : ProcessInfo.processInfo.systemUptime
                        try? publish()
                    })
                boot.xcodeMCPControl = xcodeMCPController?.path
            }
            if runtime.record.supportsAgentVMGuest, isOrdinarySession {
                boot.waitingForFirstGuestUntil = ProcessInfo.processInfo.systemUptime + 45
            }
            guestStatus = GuestStatusListener(
                device: device, requestsDetails: runtime.record.temporaryTest == true,
                setupPlan: { [weak self] in self?.guestSetupSnapshot },
                codexMigration: { [weak self] in self?.codexMigration?.request },
                observesSystem: { [weak self] in
                    guard let self else { return false }
                    return isOrdinarySession
                },
                requestsExec: { [weak self] in
                    guard let self, let commands = guestCommands else { return false }
                    return commands.readiness != .revoked && !checkStartupUpdate && boot.guestUpdate?.pending != true
                },
                computerName: runtime.record.temporaryTest == true
                    ? nil : guestNameTarget,
                onContact: { [weak self] contact in self?.recordGuestContact(contact) })
            if relayAvailable && refreshRun == nil || installerStorage != nil, codexMigration == nil {
                if let installerStorage {
                    installerService = VMInstallerService(
                        storage: installerStorage,
                        current: { [weak self] in
                            guard let self, !finishing, machine?.state == .running, boot.shutdown == nil,
                                pendingUpdate == nil, codexMigration == nil, !checkStartupUpdate,
                                isOrdinarySession, runtime.canUseInstallationQueue()
                            else { return nil }
                            return boot.liveGuestBuild()?.session
                        },
                        queue: runtime.installationQueue, boot: boot.id,
                        queueSupported: { [weak self] in self?.boot.liveGuestBuild()?.supportsQueue == true },
                        xcodeSetupSupported: { [weak self] in
                            self?.boot.liveGuestBuild()?.supportsXcodeSetup == true
                        },
                        packagesSupported: { [weak self] in self?.boot.liveGuestBuild()?.supportsPackages == true },
                        updatesSupported: { [weak self] in
                            self?.boot.liveGuestBuild()?.supportsSoftwareUpdates == true
                        },
                        homebrewSearchSupported: { [weak self] in
                            self?.boot.liveGuestBuild()?.supportsHomebrewSearch == true
                        },
                        onlineToolsSupported: { [weak self] in
                            self?.boot.liveGuestBuild()?.supportsOnlineTools == true
                        },
                        networkConnected: { [weak self] in self?.boot.networkConnected == true },
                        workerAvailable: { [weak self] in self?.boot.liveGuestBuild()?.matchesInstallerBuild == true },
                        packageAttention: { [weak self] jobs in
                            guard let self, !finishing else { return }
                            let previous = boot.pendingInstallerJob
                            checkInstallerBuild()
                            let supportsSearch = boot.liveGuestBuild()?.supportsHomebrewSearch == true
                            let notices = jobs.map {
                                if $0.package?.identity.kind == .cask, !supportsSearch {
                                    return ($0.id, "\($0.target.title) · Choose Update Guest… in Manager.")
                                }
                                let status =
                                    $0.id == boot.pendingInstallerJob ? "Matching Guest build required" : $0.title
                                return ($0.id, "\($0.target.title) · \(status)")
                            }
                            let messages = Dictionary(uniqueKeysWithValues: notices)
                            guard messages != boot.packageAttention || previous != boot.pendingInstallerJob else {
                                return
                            }
                            boot.packageAttention = messages
                            try? publish()
                        },
                        shutdown: { [weak self] in
                            guard let self, !finishing, boot.shutdown == nil, machine?.state == .running,
                                boot.liveGuestBuild()?.supportsQueue == true,
                                guestCommands == nil, administratorController?.active != true,
                                xcodeMCPController?.active != true, consoleStatus.passwordRequest == nil,
                                consoleStatus.administratorEnrollment == nil
                            else { return }
                            requestStop()
                        },
                        firstLaunch: { [weak self] job in
                            guard let self, !finishing, boot.xcodeFirstLaunch != job else { return }
                            boot.xcodeFirstLaunch = job
                            try? publish()
                        },
                        report: { [weak self] progress in
                            guard let self, !finishing else { return }
                            boot.installer = progress
                            if !progress.busy, boot.shutdown == nil {
                                boot.shutdownHint = nil
                                consoleStatus.shutdownHint = nil
                            }
                            try? publish()
                        },
                        clearProgress: { [weak self] request in
                            guard let self, !finishing, boot.installer?.request == request else { return }
                            boot.installer = nil
                            try? publish()
                        },
                        inventoryStatus: { [weak self] problem in
                            guard let self, !finishing else { return }
                            boot.inventoryProblem = problem
                            try? publish()
                        })
                    installerService?.listen(on: device)
                }
                guestUpdateController = try? VMGuestUpdateController(
                    device: device, authorize: { [weak self] in self?.authorizeGuestAction($0) == true },
                    addShare: { [weak self] vm, request in
                        self?.addShare(vm: vm, request: request) ?? .init(problem: "The VM has stopped.")
                    },
                    claim: { [weak self] in self?.claimUpdate($0) == true })
                boot.guestUpdateControl = guestUpdateController?.path
            }
            checkStartupUpdate = checkStartupUpdate && guestUpdateController != nil && runtime.canStartGuestCommands()
            guestStatus?.checkingUpdate = checkStartupUpdate
        }
        var statusWarning: String?
        do {
            try publish()
        } catch {
            guard firstStartup else { throw error }
            let warning = "The VM is running, but AgentVM could not save its startup status. Use the guest console."
            statusWarning = warning
            NSLog("%@", warning)
        }
        if showOnStart || statusWarning != nil { showConsole() }
        if let statusWarning { present(AgentVMError(statusWarning)) }
        // Registration can run before the new boot snapshot exists.
        await VMAttentionNotifications.shared.removeStaleAlerts()

        let networkProbe = privateNetworkProof == nil ? nil : Task { await observePrivateNetworkProof() }
        defer { networkProbe?.cancel() }
        while !Task.isCancelled {
            allowVerifiedNetworking()
            if let guestCommands {
                guestCommands.expire()
                if boot.guestCommandReadiness != guestCommands.readiness {
                    boot.guestCommandReadiness = guestCommands.readiness
                    try? publish()
                }
            }
            advanceRelay()
            installerService?.observe(boot.shutdownSession)
            if !boot.guestIsConnected(), consoleStatus.attention.contains(where: { $0.id.reason != .shutdown }) {
                clearGuestAttention()
                try? publish()
            }
            if let updateDeadline, .now >= updateDeadline { finishUpdate(.unconfirmed) }
            if let revealDeadline, .now >= revealDeadline || window?.isVisible != true {
                refreshWorkspace(boot.liveGuestBuild(), changed: true)
                try? publish()
            }
            advanceCodexMigration(on: vm)
            if consume(.console) { showConsole() }
            if let request = consoleStatus.attention.first(where: { $0.id.reason == .shutdown }),
                (try? FileManager.default.removeItem(at: runtime.stopWaitingFile(request.id))) != nil
            {
                stopWaiting(request.id)
            }
            consoleToolbar?.updateNotices()
            let foreground = window?.isKeyWindow == true && window?.isVisible == true && NSApp.isActive
            VMAttentionNotifications.shared.reconcile(
                consoleStatus.attention, name: runtime.record.name, foreground: foreground)
            for request in consoleStatus.attention {
                if (try? FileManager.default.removeItem(at: runtime.attentionFile(request.id))) != nil {
                    showConsole()
                }
            }
            if consume(.stop) { requestStop() }
            offerForceStopIfOverdue()
            if consume(.forceStop) { forceStop() }
            #if DEBUG
                if consume(.clipboardProof), AgentVMEntry.permitsClipboardProof(in: runtime.library) {
                    runClipboardProof()
                }
                if consume(.connectivityProof), AgentVMEntry.permitsClipboardProof(in: runtime.library) {
                    runConnectivityProof()
                }
                if AgentVMEntry.permitsRelayConnectivityProof(in: runtime.library) {
                    if consume(.detachRelayProofNetwork) { changeNetwork(false) }
                    if consume(.attachRelayProofNetwork) { changeNetwork(true) }
                }
            #endif
            if privateNetworkProof == .verify, runtime.automaticSetupAccount != nil,
                consume(.detachPrivateSetup), boot.privateSetupEnded != true
            {
                detachPrivateProofNetwork()
                if boot.privateSetupEnded == true { privateSetupWatchdog?.cancel() }
                try publish()
            }
            do {
                try await Task.sleep(for: .milliseconds(150))
            } catch is CancellationError {
                return
            }
        }
    }

    private var isOrdinarySession: Bool {
        runtime.record.temporaryTest != true && (privateNetworkProof == nil || verifiedNetworkAvailable)
    }

    private var relayAvailable: Bool {
        isOrdinarySession && privateNetworkProof == nil && developerToolsJob == nil && runtime.record.isCloneSource
    }

    private var relayGuest: GuestExecWire.Session? {
        guard relayAvailable, !finishing, boot.shutdown == nil, machine?.state == .running,
            guestCommands?.readiness == .ready,
            let guest = guestCommands?.pinnedGuest, GuestOpenAIRoute.supportsShared(version: guest.openAIRouteVersion)
        else { return nil }
        return guest
    }

    private func setRelayStatus(_ status: VMRelayStatus?) {
        guard boot.relay != status else { return }
        boot.relay = status
        consoleToolbar?.updateRelay(status)
        try? publish()
    }

    private func advanceRelay() {
        guard relayAvailable, !finishing else { return }
        savedRelay.advance()
    }

    private var relayGuestHint: String {
        if guestCommands == nil { return "Enable Guest Commands for this VM’s next start." }
        if guestCommands?.readiness == .revoked { return VMGuestCommandReadiness.recovery }
        if guestCommands?.readiness == .unsupported || guestCommands?.readiness == .ready {
            return "Update AgentVM-Guest using AgentVM Setup, then restart the VM."
        }
        return "Waiting for the approved guest user to sign in and start AgentVM-Guest."
    }

    private func allowRelay() {
        guard let window, window.attachedSheet == nil, isOrdinarySession else { return }
        guard let guest = relayGuest else {
            present(AgentVMError(relayGuestHint))
            return
        }
        do {
            let account = try VMChatGPTCommand.selectedRelayAccount()
            let alert = NSAlert()
            alert.messageText = "Allow ChatGPT for “\(runtime.record.name)”?"
            alert.informativeText =
                "\(account.identity)\n\n"
                + "Allow the signed-in guest user (ID \(guest.effectiveUser)) to use this account through the Mac. "
                + "Later boots will reconnect after this user signs in, with either VM network setting. "
                + "Use Turn Off in the Relay menu to revoke access."
            alert.addButton(withTitle: "Allow for This VM")
            alert.addButton(withTitle: "Cancel")
            alert.beginSheetModal(for: window) { [weak self] response in
                guard let self, response == .alertFirstButtonReturn, relayGuest == guest else { return }
                do {
                    let permission = VMRelayAuthorization(
                        id: UUID(), vm: runtime.record.id, registration: account.id, guestUser: guest.effectiveUser)
                    try runtime.authorizeRelay(permission)
                    advanceRelay()
                } catch { present(error) }
            }
        } catch { present(error) }
    }

    private func retryRelay() {
        guard relayAvailable, !finishing else { return }
        savedRelay.retry()
    }

    private func turnOffRelay() {
        do {
            try runtime.disableRelay()
            advanceRelay()
        } catch { present(error) }
    }

    private func advanceCodexMigration(on machine: VZVirtualMachine) {
        if let job = codexMigration {
            let update = job.update(deadline: codexMigrationConnectionDeadline) {
                GuestSetupShare.unmountCodexMigration(job, from: machine)
            }
            switch update {
            case .finished:
                codexMigration = nil
                codexMigrationConnectionDeadline = nil
            case .waitingForGuest:
                codexMigrationConnectionDeadline = nil
                return
            case .working:
                return
            }
        }
        let command = runtime.session(boot.id).appending(path: VMCodexMigration.command)
        guard FileManager.default.fileExists(atPath: command.path) else { return }
        guestCommands?.revoke()
        guard let request = try? GuestCodexMigration.read(GuestCodexMigration.Request.self, at: command),
            let job = try? VMCodexMigration.Job.accept(request, runtime: runtime, boot: boot)
        else { return }
        guard privateNetworkProof == nil, runtime.record.isCloneSource, developerToolsJob == nil else {
            try? job.rejectAdmission(consuming: command)
            return
        }
        do {
            try GuestSetupShare.mountCodexMigration(job, on: machine)
            codexMigration = job
            codexMigrationConnectionDeadline = .now + .seconds(60)
            try? job.consumeCommand(at: command)
        } catch {
            GuestSetupShare.unmountCodexMigration(job, from: machine)
            try? job.rejectAdmission(consuming: command)
        }
    }

    private var canChangeNetwork: Bool { isOrdinarySession }

    private func allowVerifiedNetworking() {
        guard privateNetworkProof == .verify, !verifiedNetworkAvailable,
            let device = machine?.networkDevices.first, device.attachment == nil,
            boot.hasVerifiedGuestSetup(try? runtime.readGuestSetupJournal())
        else { return }
        verifiedNetworkAvailable = true
        activateInstallersAfterGuestSetup()
        if canChangeNetwork, let window { consoleToolbar?.allowNetworkChanges(on: window) }
    }

    private var guestSetupSnapshot: GuestSetupPlan? {
        guard isOrdinarySession else { return nil }
        if let refreshRun { return refreshRun.snapshot(shutdown: boot.shutdown) }
        guard runtime.record.setupPlan != nil else { return nil }
        var plan = try? runtime.setupSnapshot(boot: boot)
        if administratorEnrollment?.acceptsEnrollment == true, boot.shutdown == nil {
            plan?.offersAdministratorEnrollment = true
        }
        return plan
    }

    private func didAttachInstallers(_ job: GuestDeveloperToolsJob) {
        boot.installerShare = .attached
        boot.additionalInstallerFiles = job.hasAdditionalFiles
    }

    private func activateInstallersAfterGuestSetup() {
        guard let job = developerToolsJob, let run = developerToolsRun, let machine else { return }
        do {
            try GuestSetupShare.addInstallers(run.directory, to: machine)
            didAttachInstallers(job)
            try publish()
        } catch {
            boot.installerShare = .unavailable
            boot.additionalInstallerFiles = nil
            boot.startupWarning = "\(error.localizedDescription) \(VMStartup.installerRetryHint)"
            if job.hasAdditionalFiles == true { try? runtime.saveSetupShareFailure(bootID: boot.id) }
            try? publish()
        }
    }

    private func preparePrivateNetworkProof(_ proof: VMPrivateSetupProof) throws {
        let seconds = proof == .network ? 40 : 120
        let expiry = ContinuousClock.now + .seconds(seconds)
        boot.privateSetupLeaseUntil = ProcessInfo.processInfo.systemUptime + TimeInterval(seconds)
        let stored = try String(contentsOf: runtime.directory.appending(path: "mac-address"), encoding: .utf8)
        guard let address = VZMACAddress(string: stored) else {
            throw AgentVMError("The proof VM’s network identity is invalid.")
        }
        privateSetupNetwork = try VMPrivateSetupNetwork(mac: address)
        privateSetupDeadline = expiry
        privateSetupWatchdog = Task {
            do {
                try await Task.sleep(until: expiry, clock: .continuous)
            } catch {
                return
            }
            guard machine != nil else {
                FileHandle.standardError.write(Data("The private setup VM did not start before expiry.\n".utf8))
                exit(EXIT_FAILURE)
            }
            boot.privateSetupError = boot.privateSetupError ?? boot.privateSetupWaiting
            detachPrivateProofNetwork()
            guard boot.privateSetupEnded == true else {
                FileHandle.standardError.write(Data("Could not detach the expired private setup network.\n".utf8))
                finish(exitCode: EXIT_FAILURE)
                return
            }
            try? publish()
        }
    }

    private func detachPrivateProofNetwork() {
        guard let device = (machine ?? privateSetupCandidate)?.networkDevices.first else { return }
        device.attachment = nil
        guard device.attachment == nil else { return }
        boot.privateSetupEnded = true
        privateSetupNetwork = nil
        privateSetupCandidate = nil
        boot.privateSetupEndpoint = nil
        boot.privateSetupWaiting = nil
        boot.privateSetupLeaseUntil = nil
    }

    private func observePrivateNetworkProof() async {
        guard let network = privateSetupNetwork, let expiry = privateSetupDeadline,
            machine?.networkDevices.first?.attachment != nil
        else {
            boot.privateSetupError = "Virtualization did not attach the proof VM’s host-only interface."
            try? publish()
            return
        }
        do {
            while ContinuousClock.now < expiry, !Task.isCancelled {
                let discovery = try await network.findEndpoint(until: expiry)
                guard !Task.isCancelled, privateSetupNetwork != nil, ContinuousClock.now < expiry else { return }
                switch discovery {
                case .waiting(let message):
                    if boot.privateSetupWaiting != message {
                        boot.privateSetupWaiting = message
                        try publish()
                    }
                case .reachable(let endpoint):
                    boot.privateSetupWaiting = nil
                    boot.privateSetupEndpoint = endpoint
                    try publish()
                    return
                }
                try await Task.sleep(for: .milliseconds(250))
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, ContinuousClock.now < expiry else { return }
            boot.privateSetupError = error.localizedDescription
            try? publish()
        }
    }

    private func startVirtualMachine() async throws -> VZVirtualMachine {
        let deadline = ContinuousClock.now + .seconds(30)
        var reported = false
        while true {
            do {
                return try await startOnce()
            } catch let failure as StartFailure {
                let error = failure.underlying
                let detail = provisioning == nil ? "\(error)" : "\(error.domain) (\(error.code))"
                guard isTemporaryStartupContention(error), ContinuousClock.now < deadline else {
                    throw AgentVMError("Virtualization failed to start the VM: \(detail)")
                }
                if !reported {
                    NSLog("Waiting for Virtualization to release the VM's startup lock: %@", detail)
                    reported = true
                }
                try await Task.sleep(for: .seconds(1))
            }
        }
    }

    typealias StartMachine = @MainActor (VZVirtualMachine, VZMacOSVirtualMachineStartOptions) async throws -> Void

    func startOnce(start: StartMachine = { try await $0.start(options: $1) }) async throws -> VZVirtualMachine {
        if let observed = runtime.lastObservedShutdownSystem() { boot.previousGuestSystem = observed }
        let baseDisk = try runtime.record.baseRevisionID.map { id in
            let store = VMBaseStore(library: runtime.library)
            _ = try store.snapshot(id)
            return store.directory(id).appending(path: "disk.asif")
        }
        let privateNetwork = privateSetupNetwork?.attachment
        let journal =
            try runtime.automaticSetupAccount != nil && privateNetworkProof == .install
            ? runtime.readGuestSetupJournal() : nil
        let result = privateNetworkProof == .install ? runtime.privateSetupResult(for: journal) : nil
        if runtime.record.supportsAgentVMGuest, runtime.record.temporaryTest != true,
            privateNetworkProof != .install,
            runtime.record.refreshSourceRevisionID == nil || refreshRun != nil,
            runtime.record.copyCodexOnUpgrade != true || runtime.canUseInstallationQueue(),
            installerStorage == nil
        {
            let storage = VMInstallerStorage(
                catalog: VMInstallerLibrary(library: runtime.library), session: runtime.session(boot.id))
            try storage.prepare()
            installerStorage = storage
        }
        let folders = runtime.sharedFoldersAtStartup(privateSetup: privateNetworkProof != nil)
        _ = try VMSharedFolder.validated(
            folders, supported: runtime.record.supportsSharedFolders, library: runtime.library)
        let configuration = try VMHardware.configuration(
            directory: runtime.directory, cpuCount: runtime.record.cpuCount, memoryGiB: runtime.record.memoryGiB,
            networkConnected: boot.networkConnected, offersGuestSetup: true, baseDisk: baseDisk,
            privateNetwork: privateNetwork, privateResult: result,
            sharedFolders: folders,
            developerTools: privateNetworkProof == nil ? developerToolsRun?.directory : nil,
            setup: installerStorage?.setup)
        if let platform = configuration.platform as? VZMacPlatformConfiguration {
            runningAdministratorTarget = try .vm(
                runtime.record.id, machineIdentity: platform.machineIdentifier.dataRepresentation)
        }
        let candidate = VZVirtualMachine(configuration: configuration, queue: .main)
        if privateNetworkProof != nil { privateSetupCandidate = candidate }
        let options: VZMacOSVirtualMachineStartOptions
        if let provisioning, let account = runtime.record.guestAccount ?? provisioning.proofAccount {
            let automaticSetup = privateNetworkProof == .install && runtime.automaticSetupAccount != nil
            options = try account.startOptions(
                password: provisioning.password, automaticLogin: automaticSetup || provisioning.proofAccount != nil,
                temporaryRemoteLogin: automaticSetup)
        } else {
            options = VZMacOSVirtualMachineStartOptions()
        }
        try Task.checkCancellation()
        // Once Virtualization attempts the boot, the disk and auxiliary storage may have changed.
        try runtime.clearCleanShutdown()
        do {
            try await start(candidate, options)
        } catch {
            throw StartFailure(underlying: error as NSError)
        }
        return candidate
    }

    private func isTemporaryStartupContention(_ error: NSError) -> Bool {
        guard error.domain == VZErrorDomain, error.code == VZError.Code.invalidVirtualMachineConfiguration.rawValue,
            let cause = error.userInfo[NSUnderlyingErrorKey] as? NSError, cause.domain == NSPOSIXErrorDomain,
            cause.code == Int(EAGAIN)
        else {
            return false
        }
        if let path = cause.userInfo[NSFilePathErrorKey] as? String {
            let auxiliary = runtime.directory.appending(path: "auxiliary").resolvingSymlinksInPath()
            return URL(filePath: path).resolvingSymlinksInPath().path == auxiliary.path
        }
        return true
    }

    private func acquireRuntime() throws {
        try runtime.library.requireOwnedDirectory(runtime.directory)
        let transition = try VMFileLock(at: runtime.stateLock, wait: true)
        defer { transition.release() }
        let lease = try VMFileLock(at: runtime.lock)
        let recordFile = runtime.directory.appending(path: "vm.json")
        _ = try VMFileIdentity(of: recordFile)
        guard try runtime.library.read(VMRecord.self, from: recordFile) == runtime.record else {
            throw AgentVMError("The saved VM record changed before startup.")
        }
        if runtime.record.temporaryTest == true {
            try VMBaseTestStore(library: runtime.library).authorizeBoot(of: runtime.record, bootID: boot.id)
        }
        if runtime.record.temporaryClone == true {
            let trash = VMLibraryTrash(library: runtime.library)
            temporaryCloneToRetire = try trash.candidate(for: .vm(runtime.record))
        }
        try runtime.checkPrivateSetupBoot(privateNetworkProof, bootID: boot.id, provisioning: provisioning)
        try runtime.checkGuestAccountInput(provisioning)
        if privateNetworkProof == .install, runtime.automaticSetupAccount != nil {
            try runtime.recordPrivateSetupClaim(bootID: boot.id)
        }
        if privateNetworkProof != nil { try FileManager.default.removeItem(at: runtime.privateSetupTicket) }
        lock = lease
        if FileManager.default.fileExists(atPath: runtime.statusFile.path) {
            try FileManager.default.removeItem(at: runtime.statusFile)
        }
    }

    private func publish() throws {
        consoleStatus.attention = boot.attention(for: runtime.record.id)
        #if DEBUG
            boot.consoleVisible = window?.isVisible == true && window?.isMiniaturized == false
            boot.networkAttached = machine?.networkDevices.contains { $0.attachment != nil }
        #endif
        try runtime.library.write(boot, to: runtime.statusFile)
    }

    private func clearGuestAttention() {
        boot.xcodeFirstLaunch = nil
        boot.packageAttention = nil
        boot.sessionSettings = nil
    }

    private var guestNameTarget: GuestComputerName {
        var target = GuestComputerName(vm: runtime.record.id, name: runtime.record.name)
        target.lockReview = boot.lockReview
        return target
    }

    private func recordGuestContact(_ contact: GuestStatusWire.Contact) {
        guard !finishing, machine?.state == .running else { return }
        if let verifiedNever, contact.checkedSystem,
            contact.shutdownSession != desktopShutdown?.session
                || contact.sessionSettings?.unattendedReadiness != true
                || contact.sessionSettings?.login != verifiedNever
        {
            self.verifiedNever = nil
        }
        if !boot.guestIsConnected() || (contact.checkedSystem && contact.shutdownSession != boot.shutdownSession) {
            clearGuestAttention()
        }
        if !boot.guestIsConnected() || (contact.checkedExec && contact.exec?.session != boot.xcodeMCP?.session) {
            boot.xcodeMCP = nil
            boot.xcodeMCPObservedAt = nil
        }
        if !boot.guestIsConnected() { boot.shutdownSession = nil }
        if !boot.guestIsConnected() { boot.guestBuild = nil }
        if !boot.guestIsConnected() { boot.administrator = nil }
        let uptime = ProcessInfo.processInfo.systemUptime
        boot.observeClock(contact, at: uptime)
        boot.lastGuestContact = uptime
        if boot.waitingForFirstGuestUntil != nil { boot.waitingForFirstBuildUntil = uptime + 5 }
        boot.waitingForFirstGuestUntil = nil
        if contact.checkedWorkspace {
            boot.projectReport = contact.workspace
            boot.projectReportTime = contact.workspace == nil ? nil : uptime
            if let report = boot.liveProjects(), let cleaned = report.cleaned {
                boot.retiredProjects?.removeAll { cleaned.contains($0.backing) }
                let remaining = Set((boot.retiredProjects ?? []).map(\.id))
                boot.disconnectedShares?.removeAll { folder in
                    !remaining.contains(folder.id)
                }
            }
        }
        if contact.checkedSystem, xcodeMCPController?.active != true {
            boot.xcodeMCP = contact.xcodeMCP
            boot.xcodeMCPObservedAt = contact.xcodeMCP == nil ? nil : boot.lastGuestContact
        }
        if contact.checkedSystem {
            boot.shutdownSession = contact.shutdownSession
            refreshWorkspace(contact.guestBuild)
            boot.sessionSettings = contact.sessionSettings
            boot.computerName = contact.computerName
            boot.guestBuild = contact.guestBuild
            if boot.guestBuild?.offered != offeredGuest { boot.guestBuild?.offered = nil }
            if boot.guestBuild != nil { boot.waitingForFirstBuildUntil = nil }
            boot.guestBuildObservedAt = boot.guestBuild == nil ? nil : uptime
            checkInstallerBuild()
            if let report = boot.liveGuestBuild(), report.session != boot.guestUpdateSession {
                boot.startupUpdateFailure = nil
            }
            if checkStartupUpdate, startupCheck.isComplete(boot.liveGuestBuild()) {
                checkStartupUpdate = false
                guestStatus?.checkingUpdate = false
                startAutomaticUpdate()
            }
            if let request = pendingUpdate, let report = boot.liveGuestBuild() {
                if boot.guestUpdate == .reconnecting, request.confirms(report) {
                    if automaticUpdate, let guestCommands {
                        if let session = report.execSession, session.version == GuestExecWire.version {
                            guestCommands.requiredSession = session
                            finishUpdate(.updated)
                        } else {
                            finishUpdate(.unconfirmed)
                        }
                    } else {
                        finishUpdate(.updated)
                    }
                } else if !request.matches(report) {
                    finishUpdate(.unconfirmed)
                }
            }
            observeDesktopShutdown(contact)
            if let administratorController {
                administratorController.observe(contact.administrator)
            } else {
                boot.administrator = passwordCopyStatus(for: contact.administrator)
            }
            guestStatus?.administrator = boot.administrator
        }
        if let guestCommands {
            guestCommands.observe(contact)
            boot.guestCommandReadiness = guestCommands.readiness
        }
        if let details = contact.details { boot.guestDetails = details }
        if let system = contact.guestSystem { boot.guestSystem = system }
        if isOrdinarySession, runtime.record.setupPlan != nil {
            do {
                try runtime.recordSetupGuestContact(
                    contact.setupAction, restartEvidence: contact.restartEvidence,
                    supportsUnattendedUse: contact.supportsUnattendedUse, boot: boot)
                boot.unattendedUse = try runtime.unattendedChoice()
            } catch {
                NSLog("Could not save setup plan progress: %@", error.localizedDescription)
            }
        }
        if isOrdinarySession { recordRefreshGuestContact(contact) }
        if boot.guestSetupCompleted != true {
            do {
                try Data().write(to: runtime.guestSetupReceipt, options: .atomic)
                boot.guestSetupCompleted = true
            } catch {
                NSLog("Could not save guest setup progress: %@", error.localizedDescription)
            }
        }
        do {
            try publish()
        } catch {
            NSLog("Could not publish AgentVM-Guest status: %@", error.localizedDescription)
        }
    }

    private func checkInstallerBuild() {
        guard installerService != nil, boot.liveGuestBuild()?.matchesInstallerBuild == false else {
            boot.pendingInstallerJob = nil
            return
        }
        boot.pendingInstallerJob = try? runtime.installationQueue.read().installerJob(connected: boot.networkConnected)
    }

    private func refreshWorkspace(_ report: GuestBuild.Report?, changed: Bool = false, reveal: UUID? = nil) {
        guard runtime.record.isCloneSource, privateNetworkProof == nil, refreshRun == nil,
            let report, report.supportsWorkspace == true, report.session == boot.shutdownSession,
            boot.shutdown == nil, !finishing
        else {
            boot.workspace = nil
            guestStatus?.workspace = nil
            revealDeadline = nil
            return
        }
        let projects = (boot.activeShares ?? []).compactMap { boot.project(for: $0) }
        if !changed, boot.workspace?.session == report.session, boot.workspace?.projects == projects { return }
        let request = GuestWorkspace.Request(
            boot: boot.id, session: report.session, revision: UUID(), projects: projects, retired: boot.retiredProjects,
            reveal: reveal)
        revealDeadline = reveal == nil ? nil : .now + .seconds(30)
        boot.workspace = request
        boot.projectReport = nil
        boot.projectReportTime = nil
        guestStatus?.workspace = request
    }

    private func startAutomaticUpdate() {
        guard guestCommands?.pinnedGuest == nil, guestCommands?.readiness != .revoked,
            let report = boot.liveGuestBuild(), let request = boot.updateRequest(for: report)
        else { return }
        automaticUpdate = true
        if !approveUpdate(request) { finishUpdate(.unconfirmed) }
    }

    private func canReplaceGuest(_ request: GuestUpdate.Request) -> Bool {
        guard !finishing, machine?.state == .running, relayAvailable, refreshRun == nil, codexMigration == nil,
            boot.shutdown == nil,
            !automaticUpdate
                || (guestCommands?.pinnedGuest == nil && guestCommands?.readiness != .revoked),
            runtime.canStartGuestCommands(), guestCommands?.hasActiveWork != true, installerService?.busy != true,
            xcodeMCPController?.active != true, administratorController?.active != true,
            consoleStatus.administratorEnrollment == nil,
            consoleStatus.passwordRequest == nil, let report = boot.liveGuestBuild(), request.hostBoot == boot.id,
            request.matches(report)
        else { return false }
        if let job = request.installerJob {
            return (try? runtime.installationQueue.read().installerJob(connected: boot.networkConnected)) == job
        }
        return true
    }

    private func authorizeGuestAction(_ approval: VMGuestUpdateController.Approval) -> Bool {
        guard approval.vm == runtime.record.id else { return false }
        switch approval.action {
        case .addShare: return false
        case .update(let request): return approveUpdate(request)
        case .inventory(let id, let session, let check):
            guard id == boot.id, boot.liveGuestBuild()?.supportsInstallers == true else { return false }
            return installerService?.requestInventory(session: session, check: check) == true
        case .updates(let id, let session, let check, let revision, let updates):
            guard id == boot.id, boot.liveGuestBuild()?.supportsQueue == true, let installerService else {
                return false
            }
            do {
                try installerService.enqueueUpdates(updates, session: session, check: check, revision: revision)
                return true
            } catch {
                return false
            }
        case .editQueue(let id, let session, let edit, let revision):
            guard id == boot.id, boot.liveGuestBuild()?.supportsQueue == true, let installerService else {
                return false
            }
            return (try? installerService.editQueue(edit, revision: revision, session: session)) != nil
        }
    }

    private func addShare(vm: UUID, request: VMShareRequest) -> VMShareReply {
        do {
            guard vm == runtime.record.id, let machine, machine.state == .running,
                !finishing, !checkStartupUpdate, pendingUpdate == nil, boot.shutdown == nil,
                privateNetworkProof == nil, refreshRun == nil, codexMigration == nil,
                runtime.record.temporaryClone != true, runtime.canStartGuestCommands()
            else { throw AgentVMError("Finish setup or maintenance before sharing a project with this VM.") }
            let launch = try VMFileLock(at: runtime.directory.appending(path: "launch.lock"))
            defer { launch.release() }
            let catalog = try VMFileLock(at: runtime.library.root.appending(path: "publish.lock"))
            defer { catalog.release() }
            let url = runtime.directory.appending(path: "vm.json")
            var record = try runtime.library.read(VMRecord.self, from: url)
            guard record.id == vm, record.isCloneSource, record.supportsSharedFolders,
                (record.sharedFolders ?? []) == savedShares, let active = boot.activeShares
            else { throw AgentVMError("The VM’s saved folders changed. Reopen Shared Folders.") }
            try request.validate(against: boot, saved: savedShares, in: runtime.library)
            if request.revealInFinder == true, window?.isVisible != true {
                throw AgentVMError("The console closed. Open it again to share the folder.")
            }
            let device = try GuestSetupShare.liveDevice(in: machine)
            guard let current = device.share as? VZMultipleDirectoryShare, let setup = installerStorage?.setup else {
                throw AgentVMError("The VM’s shared folders are unavailable.")
            }
            let folder = request.folder
            let attaching: Bool
            switch request.action {
            case .add, .reconnect: attaching = true
            case .disconnect, .remove: attaching = false
            }
            if attaching || active.contains(folder) {
                guard var project = boot.project(for: folder) else {
                    throw AgentVMError("Missing project identity.")
                }
                if attaching { project.connection = UUID() }
                let updated = try GuestSetupShare.changing(
                    folder, in: current, boot: boot, adding: attaching, mountName: project.mountName, setup: setup,
                    installers: developerToolsRun?.directory)
                if request.action == .add(save: true) {
                    record.sharedFolders = savedShares + [folder]
                    try runtime.library.write(record, to: url)
                    savedShares.append(folder)
                }
                device.share = updated
                guard GuestSetupShare.matches(device.share, expected: updated) else {
                    boot.unconfirmedShare = folder
                    try? publish()
                    let prefix = savedShares.contains(folder) ? "Saved for future starts. " : ""
                    return .init(problem: prefix + "Access could not be confirmed. Shut down to review sharing.")
                }
                if attaching {
                    boot.activeShares = active + [folder]
                    var mounts = boot.mountIDs ?? [:]
                    mounts[folder.id] = project.backing
                    boot.mountIDs = mounts
                    boot.disconnectedShares?.removeAll { $0.id == folder.id }
                } else {
                    boot.activeShares = active.filter { $0.id != folder.id }
                    var mounts = boot.mountIDs ?? [:]
                    mounts[folder.id] = project.backing
                    boot.mountIDs = mounts
                    boot.retiredProjects = (boot.retiredProjects ?? []) + [project]
                    boot.disconnectedShares = (boot.disconnectedShares ?? []) + [folder]
                }
            }
            let reveal = request.revealInFinder == true ? boot.project(for: folder)?.backing : nil
            refreshWorkspace(boot.liveGuestBuild(), changed: true, reveal: reveal)
            if case .add = request.action, request.rememberAccess == true, record.newFolderReadOnly != folder.readOnly {
                record.lastInteractiveShareReadOnly = folder.readOnly
                do {
                    try runtime.library.write(record, to: url)
                } catch {
                    try? publish()
                    return .init(problem: "The folder is shared, but AgentVM could not remember the access choice.")
                }
            }
            if request.action == .remove {
                let remaining = savedShares.filter { $0.id != folder.id }
                record.sharedFolders = remaining.isEmpty ? nil : remaining
                do {
                    try runtime.library.write(record, to: url)
                    savedShares = remaining
                } catch {
                    try? publish()
                    return .init(problem: "Disconnected for this boot. The project is still saved for future starts.")
                }
            }
            try publish()
            return .init()
        } catch {
            return .init(problem: error.localizedDescription)
        }
    }

    private func approveUpdate(_ request: GuestUpdate.Request) -> Bool {
        guard pendingUpdate == nil, canReplaceGuest(request), let guestStatus else { return false }
        pendingUpdate = request
        updateDeadline = .now + .seconds(15)
        boot.recordGuestUpdate(.launching, at: ProcessInfo.processInfo.systemUptime)
        guestStatus.update = request
        try? publish()
        return true
    }

    private func claimUpdate(_ claim: GuestUpdate.Claim) -> Bool {
        guard let request = pendingUpdate, boot.guestUpdate == .launching,
            let updateDeadline, .now < updateDeadline, claim.matches(request), canReplaceGuest(request)
        else { return false }
        boot.guestUpdate = .reconnecting
        self.updateDeadline = .now + .seconds(45)
        guestStatus?.checkingUpdate = true
        if !automaticUpdate { guestCommands?.revoke() }
        boot.guestCommandReadiness = guestCommands?.readiness
        try? publish()
        return true
    }

    private func finishUpdate(_ result: GuestUpdate.Phase) {
        boot.recordGuestUpdate(result, at: ProcessInfo.processInfo.systemUptime)
        if automaticUpdate, result == .unconfirmed {
            guestCommands?.revoke()
            boot.guestCommandReadiness = guestCommands?.readiness
            boot.startupUpdateFailure =
                "Couldn’t confirm the Guest update. Open Console and check AgentVM-Guest in AgentVM Setup."
        }
        automaticUpdate = false
        guestStatus?.checkingUpdate = false
        guestStatus?.update = nil
        pendingUpdate = nil
        updateDeadline = nil
        try? publish()
    }

    private func recordRefreshGuestContact(_ contact: GuestStatusWire.Contact) {
        guard var refresh = refreshRun, let evidence = contact.restartEvidence, evidence.consoleUser != 0
        else { return }
        if contact.refreshAction?.kind != .finalize, let system = evidence.guestSystem, system.version != nil {
            boot.guestSystem = system
        }
        let previous = refresh.progress
        guard let queue = try? runtime.installationQueue.read() else { return }
        refresh.progress.observeQueue(queue)
        let retryingRefresh = boot.shutdown == .forceAvailable && refresh.handledFinalizeID != nil
        let shouldFinalize = refresh.receive(
            evidence, action: contact.refreshAction, canRequestShutdown: boot.shutdown == nil || retryingRefresh)
        if refresh.progress != previous {
            do {
                try runtime.writeRefreshProgress(refresh.progress)
            } catch {
                refresh.progress = previous
                NSLog("Could not save refresh progress: %@", error.localizedDescription)
            }
        }
        refreshRun = refresh
        if shouldFinalize {
            _ = requestStop(finalizingRefresh: true, retryingRefresh: retryingRefresh)
        }
    }

    private func retireDeveloperToolsMedia() {
        guard let run = developerToolsRun, let identity = developerToolsIdentity else { return }
        do {
            try run.removeMedia(matching: identity)
            developerToolsIdentity = nil
        } catch {
            NSLog("Could not remove the staged Developer Tools media: %@", error.localizedDescription)
        }
    }

    private func consume(_ request: VMRuntime.Request) -> Bool {
        let url = runtime.session(boot.id).appending(path: request.rawValue)
        do {
            try FileManager.default.removeItem(at: url)
            return true
        } catch {
            return false
        }
    }

    @discardableResult
    private func requestStop(finalizingRefresh: Bool = false, retryingRefresh: Bool = false) -> Bool {
        guard !finishing, boot.shutdown == nil || retryingRefresh && boot.shutdown == .forceAvailable else {
            return false
        }
        boot.shutdownID = UUID()
        verifiedNever = nil
        let ordinary =
            isOrdinarySession && privateNetworkProof == nil && refreshRun == nil
            && runtime.canStartGuestCommands()
        let draft =
            refreshRun != nil && refreshRun?.handledFinalizeID == nil && isOrdinarySession
            && privateNetworkProof == nil && runtime.canVerifyAdministrator()
        let desktopFinalize = finalizingRefresh && refreshRun?.finalizingSession != nil
        if machine?.state == .running, boot.guestIsConnected(), let guestStatus,
            codexMigration == nil, ordinary || draft || desktopFinalize
        {
            guestStatus.checkingShutdown = true
            shutdownProbeDeadline = .now + .seconds(5)
            guestCommands?.revoke()
            updateShutdown(.waiting, hint: "Checking AgentVM-Guest…")
            return true
        }
        return requestNativeStop()
    }

    private func observeDesktopShutdown(_ contact: GuestStatusWire.Contact) {
        if let refreshRun, refreshRun.finalizingSession != nil, let current = contact.shutdownSession,
            !refreshRun.matchesFinalizingSession(current)
        {
            shutdownFailed("Guest session changed. Open Console and finalize again from the same account.")
            return
        }
        guard let guestStatus, guestStatus.checkingShutdown, boot.shutdown == .waiting else { return }
        if let deadline = shutdownProbeDeadline {
            shutdownProbeDeadline = nil
            guard .now < deadline, let session = contact.shutdownSession else {
                guestStatus.checkingShutdown = false
                _ = requestNativeStop()
                return
            }
            let request = GuestShutdown.Request(id: boot.shutdownID ?? UUID(), hostBoot: boot.id, session: session)
            if boot.unattendedUse == .configured, contact.guestBuild?.session == session,
                contact.sessionSettings?.unattendedReadiness == true, let login = contact.sessionSettings?.login,
                login.user == session.user, login.user != 0
            {
                verifiedNever = login
            }
            desktopShutdown = request
            guestStatus.shutdown = request
            trackShutdownRequest()
            updateShutdown(.waiting, hint: "Shutting down…")
            return
        }
        guard let request = desktopShutdown else { return }
        guard contact.shutdownSession == request.session else {
            verifiedNever = nil
            guestStatus.checkingShutdown = false
            updateShutdown(.waiting, hint: "Guest session changed. Open Console to check shutdown progress.")
            return
        }
        guard let result = contact.shutdownResult, result.request == request else { return }
        guestStatus.checkingShutdown = false
        switch result.outcome {
        case .submitted: break
        case .denied:
            shutdownFailed(
                "Guest could not control System Events. Review Automation in Guest or shut down from the Apple menu.")
        case .failed:
            if result.canceled == true {
                endShutdownWait("Shutdown canceled in macOS.")
            } else {
                shutdownFailed("macOS declined shutdown. Open Console to check the guest.")
            }
        case .busy:
            verifiedNever = nil
            refreshRun?.cancelFinalization()
            boot.shutdown = nil
            boot.shutdownFailure = "Finish the installation in Guest, then request shutdown again."
            boot.shutdownHint = boot.installer?.busy == true ? boot.shutdownFailure : nil
            consoleStatus.shutdownHint = boot.shutdownHint
            desktopShutdown = nil
            forceStopDeadline = nil
            try? publish()
        case .unconfirmed:
            verifiedNever = nil
            updateShutdown(.waiting, hint: "Shutdown unconfirmed. Open Console to check macOS.")
        }
    }

    private func trackShutdownRequest() {
        if refreshRun?.finalizing == true {
            let deadline = ContinuousClock.now + .seconds(90)
            refreshRun?.trackShutdown(until: deadline)
            forceStopDeadline = deadline
        } else if isOrdinarySession {
            forceStopDeadline = .now + .seconds(15)
        }
    }

    private func requestNativeStop() -> Bool {
        guard let machine, machine.canRequestStop else {
            shutdownRequestFailed(AgentVMError("macOS did not accept the shutdown request."))
            return false
        }
        do {
            try machine.requestStop()
            guestCommands?.revoke()
            if isOrdinarySession {
                trackShutdownRequest()
                let hint =
                    boot.guestIsConnected()
                    ? "Open Console to confirm Shut Down if prompted."
                    : "AgentVM-Guest is unavailable. Open Console to confirm Shut Down in macOS if prompted."
                updateShutdown(.waiting, hint: hint)
            } else if runtime.record.temporaryTest == true {
                consoleStatus.shutdownHint =
                    "To finish the test, confirm Shut Down in macOS. If no prompt appears, choose Apple menu → Shut Down."
            } else {
                consoleStatus.shutdownHint =
                    "Shutdown requested. Confirm Shut Down in macOS if prompted."
            }
        } catch {
            shutdownRequestFailed(error)
            return false
        }
        return true
    }

    private var canForceStop: Bool {
        !finishing && isOrdinarySession && machine?.canStop == true
    }

    private func shutdownRequestFailed(_ error: any Error) {
        showConsole()
        if canForceStop {
            shutdownFailed("macOS did not accept the shutdown request. Open Console to shut down macOS.")
        } else {
            present(error)
        }
    }

    private func shutdownFailed(_ message: String) {
        boot.shutdownFailure = message
        updateShutdown(.forceAvailable, hint: message)
    }

    private func offerForceStopIfOverdue() {
        if let deadline = shutdownProbeDeadline, .now >= deadline {
            shutdownProbeDeadline = nil
            guestStatus?.checkingShutdown = false
            _ = requestNativeStop()
        }
        guard let deadline = forceStopDeadline, ContinuousClock.now >= deadline, canForceStop else { return }
        forceStopDeadline = nil
        updateShutdown(
            .forceAvailable, hint: "Still waiting for macOS. Open Console to check for unsaved changes or a prompt.")
    }

    private func stopWaiting(_ id: VMAttention.ID) {
        guard boot.attention(for: runtime.record.id).contains(where: { $0.id == id }) else { return }
        endShutdownWait("Stopped waiting. macOS may still shut down.")
    }

    private func endShutdownWait(_ message: String) {
        verifiedNever = nil
        refreshRun?.cancelFinalization()
        shutdownProbeDeadline = nil
        forceStopDeadline = nil
        guestStatus?.shutdown = nil
        guestStatus?.checkingShutdown = false
        desktopShutdown = nil
        boot.shutdown = nil
        boot.shutdownHint = nil
        boot.shutdownFailure = message
        consoleStatus.shutdownHint = nil
        consoleStatus.canForceStop = false
        try? publish()
    }

    private func updateShutdown(_ state: VMBoot.Shutdown, hint: String) {
        passwordRequests?.consoleClosed()
        administratorEnrollment?.revoke()
        boot.shutdown = state
        boot.shutdownHint = hint
        if state != .waiting {
            verifiedNever = nil
            refreshRun?.cancelFinalization()
            shutdownProbeDeadline = nil
            guestStatus?.shutdown = nil
            guestStatus?.checkingShutdown = false
            desktopShutdown = nil
            forceStopDeadline = nil
        } else {
            boot.shutdownFailure = nil
        }
        consoleStatus.shutdownHint = hint
        consoleStatus.canForceStop = state == .forceAvailable
        do {
            try publish()
        } catch {
            NSLog("Could not publish the VM shutdown status: %@", error.localizedDescription)
        }
    }

    private func forceStop() {
        guard boot.shutdown == .forceAvailable, canForceStop, let machine else { return }
        forceStopAttempted = true
        updateShutdown(.forcing, hint: "Force stopping the VM…")
        forceStopWork = Task {
            defer { forceStopWork = nil }
            do {
                try await machine.stop()
                finish(exitCode: EXIT_SUCCESS)
            } catch {
                guard !finishing else { return }
                if machine.state == .stopped {
                    finish(exitCode: EXIT_FAILURE)
                } else {
                    updateShutdown(.forceAvailable, hint: "Force Stop failed. You can try again.")
                    showConsole()
                    present(error)
                }
            }
        }
    }

    private func showConsole() {
        guard let machine else { return }
        if window == nil {
            let toolbar = VMConsoleToolbar(
                status: consoleStatus,
                networkConnected: boot.networkConnected,
                networkAvailable: canChangeNetwork,
                networkCanConnectLive: bootNetworkAttachment != nil,
                relayAvailable: relayAvailable,
                stop: { [weak self] in self?.requestStop() },
                changeNetwork: { [weak self] connected in self?.changeNetwork(connected) },
                sendClipboard: { [weak self] in self?.sendClipboard() },
                receiveClipboard: { [weak self] in self?.copyClipboard() },
                approvePasswordRequest: { [weak self] identity in
                    guard let self, window?.isKeyWindow == true else { return }
                    Task { await self.passwordRequests?.approve(identity) }
                }, allowRelay: { [weak self] in self?.allowRelay() }, retryRelay: { [weak self] in self?.retryRelay() },
                turnOffRelay: { [weak self] in self?.turnOffRelay() },
                openManager: { [weak self] in
                    guard let self else { return }
                    Task {
                        do { try await VMManagerActivation.open(runtime.library) } catch { present(error) }
                    }
                })
            let content = VMConsoleContent(
                display: { [weak self] captures in
                    VMConsole(machine: machine, capturesSystemShortcuts: captures) { [weak self] folder in
                        guard let self, window?.isVisible == true, !finishing else { return }
                        consoleStatus.reviewFolder(folder, in: runtime)
                    }
                },
                status: consoleStatus, name: runtime.record.name,
                approveAdministratorEnrollment: { [weak self] offer in
                    guard let self, window?.isKeyWindow == true else { return }
                    Task { await self.administratorEnrollment?.approve(offer) }
                },
                denyAdministratorEnrollment: { [weak self] offer in self?.administratorEnrollment?.deny(offer) },
                stopWaiting: { [weak self] id in self?.stopWaiting(id) },
                forceStop: { [weak self] in self?.forceStop() })
            let newWindow = VMConsolePlacement.makeWindow(rootView: content)
            newWindow.title = "AgentVM — \(runtime.record.name)"
            toolbar.attach(to: newWindow)
            newWindow.setContentSize(VMConsolePlacement.preferredContentSize)
            let placement = VMConsolePlacement(runtime: runtime) { [weak self] in
                guard let self else { return }
                passwordRequests?.consoleClosed()
                consoleStatus.shareReview = nil
                consoleStatus.shareProblem = nil
                administratorEnrollment?.revoke()
                // AppKit calls windowWillClose before the window leaves the screen.
                Task { @MainActor [weak self] in
                    guard let self, !finishing, let window, !window.isVisible, !window.isMiniaturized else { return }
                    NSApp.setActivationPolicy(.accessory)
                    #if DEBUG
                        try? publish()
                    #endif
                }
            }
            placement.restore(on: newWindow)
            window = newWindow
            consoleToolbar = toolbar
            toolbar.updateRelay(boot.relay)
            consolePlacement = placement
        }
        NSApp.setActivationPolicy(.regular)
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
        #if DEBUG
            try? publish()
        #endif
    }

    private func listenForPasswordRequests(on device: VZVirtioSocketDevice) {
        guard runtime.record.temporaryTest != true, privateNetworkProof == nil,
            let target = runningAdministratorTarget, VMAdministratorKeychain.accessGroup != nil
        else { return }
        let subject = VMAdministratorKeychain.Subject(vm: runtime.record)
        passwordRequests = GuestPasswordRequestListener(
            device: device, subject: subject, target: target, library: runtime.library,
            bootIsCurrent: { [weak self] in
                guard let self else { return false }
                return !finishing && boot.shutdown == nil && boot.guestIsConnected() && machine?.state == .running
            },
            consoleIsVisible: { [weak self] in
                guard let window = self?.window else { return false }
                return window.isVisible && !window.isMiniaturized
            },
            onUpdate: { [weak self] request, authenticating in
                self?.consoleStatus.passwordRequest = request
                self?.consoleStatus.authenticatingPasswordRequest = authenticating
                self?.consoleToolbar?.updatePasswordRequest()
            })
    }

    private func passwordCopyStatus(
        for account: GuestAdministratorVerification.Account?
    ) -> GuestAdministratorVerification.Status? {
        guard let account, account.isValid, passwordRequests != nil, boot.shutdown == nil,
            let target = runningAdministratorTarget,
            let summary = try? VMAdministratorKeychain(target: target).summary(),
            summary.matches(account)
        else { return nil }
        return .init(boot: boot.id, account: account, saved: true, generation: summary.generation, canVerify: false)
    }

    private func listenForAdministratorVerification(on device: VZVirtioSocketDevice) {
        guard isOrdinarySession, privateNetworkProof == nil, developerToolsJob == nil,
            let target = runningAdministratorTarget,
            VMAdministratorKeychain.accessGroup != nil
        else { return }
        administratorController = try? VMGuestAdministratorController(
            runtime: runtime, target: target, device: device,
            current: { [weak self] in
                guard let self, !finishing, boot.shutdown == nil, machine?.state == .running,
                    isOrdinarySession, privateNetworkProof == nil, developerToolsJob == nil, codexMigration == nil
                else { return nil }
                return boot
            },
            update: { [weak self] status in
                guard let self else { return }
                boot.administrator = status
                guestStatus?.administrator = status
                try? publish()
            })
        boot.administratorControl = administratorController?.path
    }

    private func listenForAdministratorEnrollment(on device: VZVirtioSocketDevice) {
        guard privateNetworkProof == nil, runtime.record.temporaryTest != true, runtime.record.supportsAgentVMGuest,
            let target = runningAdministratorTarget,
            VMAdministratorKeychain.accessGroup != nil
        else { return }
        let subject = VMAdministratorKeychain.Subject(vm: runtime.record)
        let plan =
            runtime.record.refreshSourceRevisionID == nil && runtime.record.guestAccount == nil
            ? runtime.record.setupPlan : nil
        let canEnroll = plan != nil && (try? VMAdministratorKeychain(target: target).summary()) == nil
        guard canEnroll || administratorController != nil else { return }
        administratorEnrollment = GuestAdministratorEnrollmentListener(
            device: device, name: runtime.record.name,
            keychain: { [weak self] offer in
                guard let self, offer.hostBoot == boot.id, !finishing, boot.shutdown == nil,
                    boot.guestIsConnected(), machine?.state == .running,
                    (try? subject.target(in: runtime.library, matching: runtime.record)) == target
                else { return nil }
                if offer.isLive {
                    guard let status = offer.status, let current = boot.administrator, current.canVerify,
                        status.matchesEntry(current)
                    else { return nil }
                } else {
                    guard canEnroll, offer.plan == plan?.id else { return nil }
                }
                return VMAdministratorKeychain(target: target)
            },
            consoleIsVisible: { [weak self] in
                guard let window = self?.window else { return false }
                return window.isVisible && !window.isMiniaturized
            },
            verify: { [weak self] offer, password, descriptor in
                guard let self, let status = offer.status, let administratorController,
                    window?.isVisible == true, window?.isMiniaturized == false
                else { throw VMAdministratorKeychain.Failure.changed }
                let candidate = try password.map {
                    try VMAdministratorKeychain.Credential(username: offer.guest.username, password: $0)
                }
                let request = VMGuestAdministratorController.Request(
                    vm: runtime.record.id, status: status, candidate: candidate)
                return try await administratorController.verify(request, client: descriptor).result
            },
            update: { [weak self] offer, authenticating in
                self?.consoleStatus.administratorEnrollment = offer
                self?.consoleStatus.authenticatingAdministratorEnrollment = authenticating
            })
        if !canEnroll { administratorEnrollment?.disableEnrollment() }
    }

    private func sendClipboard() {
        guard let device = availableClipboardDevice() else { return }
        let text: String
        do {
            text = try GuestClipboardTransfer.clipboardText(from: .general)
        } catch {
            present(error)
            return
        }
        performClipboardTransfer { try await GuestClipboardTransfer.send(text, to: device) }
    }

    private func copyClipboard() {
        guard let device = availableClipboardDevice() else { return }
        let pasteboard = NSPasteboard.general
        let changeCount = pasteboard.changeCount
        performClipboardTransfer {
            try await GuestClipboardTransfer.copy(from: device, to: pasteboard, changeCount: changeCount)
        }
    }

    private func availableClipboardDevice() -> VZVirtioSocketDevice? {
        guard clipboardWork == nil else { return nil }
        guard let device = clipboardDevice else {
            present(AgentVMError("Sign in to the VM and open AgentVM-Guest to use clipboard transfer."))
            return nil
        }
        return device
    }

    private func performClipboardTransfer(_ operation: @escaping @MainActor () async throws -> Void) {
        consoleToolbar?.setClipboardBusy(true)
        clipboardWork = Task {
            defer {
                clipboardWork = nil
                consoleToolbar?.setClipboardBusy(false)
            }
            do {
                try await operation()
            } catch is CancellationError {
                return
            } catch {
                present(error)
            }
        }
    }

    private var clipboardDevice: VZVirtioSocketDevice? {
        guard !finishing, isOrdinarySession, boot.guestIsConnected(), machine?.state == .running else {
            return nil
        }
        return machine?.socketDevices.first as? VZVirtioSocketDevice
    }

    #if DEBUG
        private func runConnectivityProof() {
            guard clipboardWork == nil, let device = clipboardDevice, boot.networkConnected,
                machine?.networkDevices.count == 1
            else { return }
            clipboardWork = Task {
                defer { clipboardWork = nil }
                var phase = "Connected guest"
                do {
                    let address = try String(
                        contentsOf: runtime.directory.appending(path: "mac-address"), encoding: .utf8)
                    let before = try await waitForGuestHTTPS(mac: address, on: device)
                    boot.connectivityProof = [before]
                    phase = "Disconnected guest"
                    changeNetwork(false)
                    guard !boot.networkConnected else { throw AgentVMError("The runner did not disconnect NAT.") }
                    let detached = try await GuestClipboardTransfer.connectivityProof(mac: address, on: device)
                    boot.connectivityProof = [before, detached]
                    let appleIP = before.transfer.remoteAddress
                    let host = await GuestSocketIO.perform { GuestConnectivityProof.requestApple(pin: appleIP) }
                    guard detached.connectionFailed, detached.pinnedAddress == appleIP,
                        host?.reachedApple == true, host?.remoteAddress == appleIP, !boot.networkConnected
                    else {
                        throw AgentVMError(
                            "Detached guest and host comparison failed. Guest: \(detached). "
                                + "Host: \(String(describing: host)).")
                    }
                    phase = "Reconnected guest"
                    changeNetwork(true)
                    await networkChange?.value
                    let after = try await waitForGuestHTTPS(mac: address, on: device)
                    guard boot.networkConnected, after.pinnedAddress == appleIP,
                        after.transfer.remoteAddress == appleIP,
                        before.bootID == detached.bootID, before.bootID == after.bootID,
                        before.interface == detached.interface, before.interface == after.interface
                    else { throw AgentVMError("The guest boot, interface, or network verification state changed.") }
                    boot.connectivityProof = [before, detached, after]
                } catch {
                    boot.connectivityProofError = "\(phase): \(error.localizedDescription)"
                }
                try? publish()
            }
        }

        private func waitForGuestHTTPS(mac: String, on device: VZVirtioSocketDevice) async throws
            -> GuestConnectivityProof
        {
            let deadline = ContinuousClock.now + .seconds(24)
            var sample: GuestConnectivityProof?
            repeat {
                let current = try await GuestClipboardTransfer.connectivityProof(mac: mac, on: device)
                if current.matchedCurrentMAC, current.transfer.reachedApple { return current }
                sample = current
                try await Task.sleep(for: .seconds(1))
            } while ContinuousClock.now < deadline
            let hint = consoleStatus.networkHint ?? ""
            throw AgentVMError("Guest HTTPS did not connect: \(String(describing: sample?.transfer)). \(hint)")
        }

        private func runClipboardProof() {
            guard clipboardWork == nil, let device = clipboardDevice, !boot.networkConnected else { return }
            clipboardWork = Task {
                defer { clipboardWork = nil }
                let board = NSPasteboard.withUniqueName()
                defer { board.releaseGlobally() }
                do {
                    let text = "AgentVM clipboard proof \(UUID().uuidString)\nΩ 🌱"
                    guard board.setString(text, forType: .string) else {
                        throw AgentVMError("Could not write the private proof clipboard.")
                    }
                    let captured = try GuestClipboardTransfer.clipboardText(from: board)
                    try await GuestClipboardTransfer.send(captured, to: device)
                    board.clearContents()
                    guard board.setString("Private Mac clipboard placeholder", forType: .string) else {
                        throw AgentVMError("Could not prepare the private clipboard for the return transfer.")
                    }
                    try await GuestClipboardTransfer.copy(from: device, to: board, changeCount: board.changeCount)
                    guard try GuestClipboardTransfer.clipboardText(from: board) == text else {
                        throw AgentVMError("The offline clipboard round trip changed the test text.")
                    }
                    boot.clipboardProofPassed = true
                } catch {
                    boot.clipboardProofPassed = false
                    NSLog("Offline clipboard proof failed: %@", error.localizedDescription)
                }
                try? publish()
            }
        }
    #endif

    private func changeNetwork(_ connected: Bool) {
        guard canChangeNetwork, networkChange == nil, machine?.state == .running else { return }
        guard let bootNetworkAttachment, let device = machine?.networkDevices.first else {
            consoleStatus.networkHint =
                "To connect networking, shut down this VM, choose Connected under Network on Startup in Manager, "
                + "then start the VM again."
            return
        }
        consoleStatus.networkHint = nil
        consoleToolbar?.setNetwork(connected: boot.networkConnected, busy: true)
        #if DEBUG
            if connected { guestCommands?.revokeOpenAIRouteProof() }
        #endif
        device.attachment = connected ? bootNetworkAttachment : nil
        if !connected {
            updateNetworkState(device, busy: false)
            return
        }
        networkChange = Task {
            defer { networkChange = nil }
            do {
                // A new attachment can be visible before Virtualization confirms the change.
                try await Task.sleep(for: .seconds(1))
            } catch { return }
            guard !finishing else { return }
            if device.attachment == nil, consoleStatus.networkHint == nil {
                consoleStatus.networkHint = "Could not connect the VM network. Restart the VM to try again."
            }
            updateNetworkState(device, busy: false)
        }
    }

    private func updateNetworkState(_ device: VZNetworkDevice, busy: Bool) {
        boot.networkConnected = device.attachment is VZNATNetworkDeviceAttachment
        consoleToolbar?.setNetwork(connected: boot.networkConnected, busy: busy)
        do {
            try publish()
        } catch {
            present(error)
        }
    }

    private func present(_ error: any Error) {
        guard let window else { return }
        NSAlert(error: error).beginSheetModal(for: window)
    }

    private func finish(exitCode: Int32, cleanShutdown: Bool = false) {
        guard !finishing else { return }
        finishing = true
        VMAttentionNotifications.shared.reconcile([], name: runtime.record.name, foreground: false)
        guestCommands?.revoke()
        guestCommands = nil
        xcodeMCPController = nil
        passwordRequests?.stop()
        passwordRequests = nil
        administratorEnrollment?.stop()
        administratorEnrollment = nil
        administratorController = nil
        self.exitCode = exitCode
        work?.cancel()
        networkChange?.cancel()
        clipboardWork?.cancel()
        let relayTask = savedRelay.finish()
        let forceStopWork = self.forceStopWork
        Task {
            await work?.value
            await relayTask?.value
            await forceStopWork?.value
            await installerService?.stop()
            installerService = nil
            consolePlacement?.flush()
            window?.close()
            window?.contentViewController = nil
            window = nil
            consoleToolbar = nil
            consolePlacement = nil
            guestStatus = nil
            if let codexMigration, let machine {
                GuestSetupShare.unmountCodexMigration(codexMigration, from: machine)
                let result = (try? codexMigration.result()) ?? .failed
                try? codexMigration.finish(result)
                self.codexMigration = nil
            }
            machine?.delegate = nil
            machine = nil
            let ownsDirectory = lock.map { ownsShutdownDirectory(holding: $0) } ?? (temporaryCloneToRetire == nil)
            if ownsDirectory { retireDeveloperToolsMedia() }
            if let lock, ownsDirectory {
                if cleanShutdown, !forceStopAttempted {
                    do {
                        try runtime.recordCleanShutdown(
                            bootID: boot.id, guestSystem: boot.guestSystem,
                            previousGuestSystem: boot.previousGuestSystem, verifiedNever: verifiedNever)
                    } catch {
                        NSLog("Could not record the clean VM shutdown: %@", error.localizedDescription)
                    }
                    if let refreshRun, refreshRun.canFinalizeCleanStop(), runtime.hasCleanShutdown(bootID: boot.id),
                        let queue = try? runtime.installationQueue.read(), refreshRun.progress.matchesQueue(queue)
                    {
                        var progress = refreshRun.progress
                        progress.finalizedBootID = boot.id
                        do {
                            try runtime.writeRefreshProgress(progress)
                        } catch {
                            NSLog("Could not save the finalized refresh: %@", error.localizedDescription)
                        }
                    }
                }
                try? FileManager.default.removeItem(at: runtime.statusFile)
                try? FileManager.default.removeItem(at: runtime.session(boot.id))
                if cleanShutdown, !forceStopAttempted, let candidate = temporaryCloneToRetire {
                    do {
                        let report = try VMLibraryTrash(library: runtime.library).retireTemporaryClone(
                            candidate, after: boot.id, holding: lock)
                        for failure in report?.credentialFailures ?? [] {
                            NSLog("Could not forget saved credentials for temporary VM: %@", failure)
                        }
                    } catch {
                        NSLog("Could not retire temporary VM: %@", error.localizedDescription)
                    }
                }
            }
            // Retain the runner and disk lease until the AppKit run loop returns.
            NSApp.stop(nil)
            if let wakeup = NSEvent.otherEvent(
                with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                context: nil, subtype: 0, data1: 0, data2: 0)
            {
                NSApp.postEvent(wakeup, atStart: true)
            }
        }
    }

    private func ownsShutdownDirectory(holding runnerLease: VMFileLock) -> Bool {
        guard let candidate = temporaryCloneToRetire else { return true }
        do {
            try VMLibraryTrash(library: runtime.library).verifyRunningDirectory(candidate, holding: runnerLease)
            return true
        } catch {
            NSLog("Could not verify the temporary VM’s shutdown directory: %@", error.localizedDescription)
            return false
        }
    }
}
