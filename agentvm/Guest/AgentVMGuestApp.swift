import AppKit
import Dispatch
import ServiceManagement
import SwiftUI

@main
enum AgentVMGuestEntry {
    @MainActor
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.first == GuestOpenAIRoute.authArgument {
            exit(GuestOpenAIAuth.run(arguments.dropFirst()))
        }
        if arguments.first == GuestOpenAIRoute.launchArgument {
            Task { exit(await GuestOpenAICodex.run(Array(arguments.dropFirst()))) }
            dispatchMain()
        }
        #if DEBUG
            if arguments.first == GuestOpenAIRouteProof.argument {
                exit(GuestOpenAIRouteProof.run(Array(arguments.dropFirst())))
            }
        #endif
        if arguments.first == GuestExecProcess.childArgument {
            GuestExecProcess.runChild(arguments.dropFirst())
        }
        if arguments.first == GuestExecProcess.workerArgument {
            GuestExecProcess.runWorker(arguments.dropFirst())
        }
        if arguments == [GuestXcodeMCPAuthorization.argument] {
            exit(GuestXcodeMCPAuthorization.run())
        }
        if arguments.first == "--private-guest-setup" {
            Task { await GuestSSHBootstrap.run(Array(arguments.dropFirst())) }
            dispatchMain()
        }
        if let mode = arguments.first,
            [
                GuestDeveloperToolsWorker.managedArgument,
                GuestDeveloperToolsWorker.installArgument,
            ].contains(mode)
        {
            GuestDeveloperToolsWorker.run(arguments)
        }
        let app = NSApplication.shared
        let delegate = GuestAppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class GuestAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let state = GuestAppState()
    private var setupWindow: NSWindow?
    private var clipboardService: GuestClipboardService?
    private var execService: GuestExecService?
    private var statusMenu: GuestStatusMenu?

    func applicationDidFinishLaunching(_ notification: Notification) {
        GuestStatusMenu.installApplicationMenus()
        let arguments = CommandLine.arguments
        if arguments.count == 3, arguments[1] == GuestUpdate.launchArgument, let id = UUID(uuidString: arguments[2]) {
            Task {
                do {
                    try await GuestInstall.performApprovedUpdate(id)
                    NSApp.terminate(nil)
                } catch {
                    state.showUpdateFailure(error)
                    showSetup()
                }
            }
            return
        }
        var showInstalledWindow = false
        if state.isInstalled {
            let pasteboard = NSPasteboard.general
            if let ownership = GuestPasswordClipboard.ownership(of: pasteboard) {
                GuestPasswordClipboard.clear(pasteboard, matching: ownership)
            }
            execService = GuestExecService(executable: Bundle.main.executableURL)
            execService?.xcodeMCPChanged = { [weak self] sample in
                self?.state.recordMCP(sample)
            }
            statusMenu = GuestStatusMenu(state: state, openAI: execService?.openAI) { [weak self] in self?.showSetup() }
            state.startStatusUpdates(
                execSession: { [weak self] in self?.execService?.session },
                showJob: { [weak self] in self?.showSetup() })
            clipboardService = GuestClipboardService()
            if arguments.contains("--open-at-login") {
                state.enableOpenAtLogin()
            }
            if arguments.contains(GuestInstall.updateCompletedArgument) {
                state.confirmUpdate()
                showInstalledWindow = true
            } else if arguments.contains(GuestInstall.showSetupArgument) {
                showInstalledWindow = true
            } else {
                state.checkForUpdate { [weak self] in self?.showSetup() }
            }
        }
        if showInstalledWindow || state.opensSetupOnLaunch { state.presentSetupOnce(showSetup) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        execService?.cancelClients()
        state.passwordRequest.cancel()
        state.passwordRequest.clearClipboard()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        state.installing || state.installers.busy ? .terminateCancel : .terminateNow
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSetup()
        return false
    }

    func showSetup() {
        if setupWindow == nil {
            let view = GuestSetupView(state: state) { [weak self] in
                self?.setupWindow?.close()
            }
            let controller = NSHostingController(rootView: view)
            let window = NSWindow(contentViewController: controller)
            window.title = state.windowTitle
            window.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.titlebarSeparatorStyle = .none
            window.isReleasedWhenClosed = false
            window.isRestorable = false
            window.delegate = self
            window.center()
            setupWindow = window
        }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        if let setupWindow {
            if setupWindow.isMiniaturized { setupWindow.deminiaturize(nil) }
            setupWindow.makeKeyAndOrderFront(nil)
            setupWindow.orderFrontRegardless()
            keepSetupWindowVisible(setupWindow)
        }
    }

    func windowDidResize(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === setupWindow else { return }
        keepSetupWindowVisible(window)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { !state.installing && !state.installers.busy }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === setupWindow else { return }
        state.clearUpdateConfirmation()
        state.dismissUpdate()
        state.administratorEnrollment.cancel()
        if !state.isInstalled {
            NSApp.terminate(nil)
            return
        }
        DispatchQueue.main.async { [weak window] in
            guard let window, !window.isVisible, !window.isMiniaturized else { return }
            NSApp.setActivationPolicy(.accessory)
        }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === setupWindow else { return }
        state.setupWindowDidAppear()
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === setupWindow,
            window.isVisible, window.occlusionState.contains(.visible)
        else { return }
        state.setupWindowDidAppear()
    }

    private func keepSetupWindowVisible(_ window: NSWindow) {
        guard window.isVisible, !window.isMiniaturized,
            let visible = (window.screen ?? NSScreen.main)?.visibleFrame
        else { return }
        let frame = window.frame
        let y = min(max(frame.minY, visible.minY), visible.maxY - frame.height)
        if y != frame.minY { window.setFrameOrigin(NSPoint(x: frame.minX, y: y)) }
    }
}

@MainActor
@Observable
final class GuestAppState {
    private(set) var connected = false
    private(set) var installing = false
    private(set) var updateConfirmed = false
    private(set) var availableBuild: GuestBuild?
    private(set) var loginStatus = SMAppService.mainApp.status
    private(set) var problem: String?
    private(set) var additionalFilesAvailable = false
    private(set) var setupPlan: GuestSetupPlan?
    private(set) var setupAction: GuestSetupPlan.Action?
    private(set) var refreshAction: GuestRefreshPlan.Action?
    private(set) var requestingRestart = false
    private(set) var sessionSettings: GuestSessionSettings?
    private(set) var namesToReview: GuestComputerName?
    private(set) var needsLockReview = false
    private(set) var permissions = GuestPermissionStatus()
    var reviewingPermissions = false
    private(set) var applyingNames = false
    var passwordRequestPresentation = 0
    let installers = GuestInstallerController()
    let passwordRequest = GuestPasswordRequestController()
    let administratorEnrollment = GuestAdministratorEnrollment()
    private(set) var administratorStatus: GuestAdministratorVerification.Status?
    @ObservationIgnored private var administratorService: GuestAdministratorVerificationService?
    @ObservationIgnored private let runningInstallation = GuestInstall.runningInstallation()
    @ObservationIgnored private var statusTask: Task<Void, Never>?
    @ObservationIgnored private let workspace = GuestWorkspaceWorker()
    @ObservationIgnored private var setupPresentation = GuestSetupPresentation(installed: GuestInstall.isInstalled)
    @ObservationIgnored private var presentedSetup = false
    @ObservationIgnored private let restartPresentation = GuestRestartPresentation()
    @ObservationIgnored private var sessionSettingsGeneration = 0
    @ObservationIgnored private var sessionSettingsCheck: Task<Void, Never>?
    @ObservationIgnored private var nameSync = GuestNameSync()
    @ObservationIgnored private var sessionSettingsValid = false
    @ObservationIgnored private var sessionSettingsReadAt: ContinuousClock.Instant?
    @ObservationIgnored private var nextSessionSettingsCheck = ContinuousClock.now
    @ObservationIgnored private var unknownSessionSettingsReads = 0
    @ObservationIgnored private var mcpCheck: Task<Void, Never>?
    @ObservationIgnored private var nextMCPCheck = ContinuousClock.now
    @ObservationIgnored private var xcodeMCP: GuestXcodeMCP?
    @ObservationIgnored private var mcpSampledAt: ContinuousClock.Instant?
    @ObservationIgnored private var codexMigration: Task<Void, Never>?
    @ObservationIgnored private var handledCodexMigration: UUID?
    @ObservationIgnored private let shutdownApp = UUID()
    @ObservationIgnored private var shutdownRequest: GuestShutdown.Request?
    @ObservationIgnored private var shutdownResult: GuestShutdown.Result?

    var shutdownSession: GuestShutdown.Session? {
        guard isInstalled, let boot = GuestBoot.id, let user = GuestBoot.consoleUser else { return nil }
        return .init(guestBoot: boot, user: user, app: shutdownApp)
    }

    var isInstalled: Bool { GuestInstall.isInstalled }
    var builds: GuestBuildComparison { GuestInstall.builds }
    var windowTitle: String {
        if isInstalled { return "AgentVM-Guest" }
        switch builds.action {
        case .install: return "Set Up AgentVM-Guest"
        case .openInstalled: return "AgentVM-Guest"
        case .replace: return "Replace AgentVM-Guest"
        }
    }
    var guestBoot: UUID? { GuestBoot.id }
    var consoleUser: UInt32? { GuestBoot.restartEvidence()?.consoleUser }
    var needsUnattendedReviewAfterRestart: Bool {
        guard let plan = setupPlan, plan.unattendedUse == .configured, let restart = plan.restart,
            !restart.verified, let baseline = restart.baselineGuestBoot, let guestBoot, baseline != guestBoot,
            let consoleUser, restart.baselineConsoleUser == consoleUser, let sessionSettings
        else { return false }
        return sessionSettings.unattendedReadiness == nil
    }
    var opensSetupOnLaunch: Bool {
        setupPresentation.opensOnLaunch && (!isInstalled || !restartPresentation.suppressWelcome(guestBoot: guestBoot))
    }

    func setupWindowDidAppear() {
        presentedSetup = true
        setupPresentation.windowDidAppear()
    }

    func presentSetupOnce(_ show: () -> Void) {
        guard !presentedSetup else { return }
        presentedSetup = true
        show()
    }

    func confirmUpdate() {
        updateConfirmed = true
    }

    func clearUpdateConfirmation() {
        updateConfirmed = false
    }

    func checkForUpdate(show: @escaping @MainActor () -> Void) {
        guard let installed = builds.installed, installed.identity == runningInstallation?.signingIdentity
        else { return }
        Task { [weak self] in
            let deadline = ContinuousClock.now + .seconds(20)
            while .now < deadline {
                try? await Task.sleep(for: .seconds(2))
                guard let self, !presentedSetup, !installing, shutdownRequest == nil else { return }
                guard connected, let mounted = await GuestInstall.mountedBuild() else { continue }
                guard !presentedSetup, connected, !installing, shutdownRequest == nil, codexMigration == nil,
                    setupPlan?.isComplete != false, !installers.busy
                else { return }
                let comparison = GuestBuildComparison(
                    opened: mounted, installed: installed, hasInstallation: true, isFromSetupShare: true)
                guard let replacement = comparison.replacement else { return }
                availableBuild = replacement
                show()
                return
            }
        }
    }

    func dismissUpdate() { availableBuild = nil }

    func showUpdateFailure(_ error: any Error) {
        problem = error.localizedDescription
    }

    func reviewUpdate() async {
        guard let availableBuild, !installing, shutdownRequest == nil else { return }
        dismissUpdate()
        do {
            try await GuestInstall.reviewMountedBuild(availableBuild)
        } catch {
            problem = error.localizedDescription
        }
    }

    func startStatusUpdates(
        execSession: @escaping @MainActor () -> GuestExecWire.Session? = { nil },
        showJob: @escaping @MainActor () -> Void
    ) {
        guard statusTask == nil else { return }
        administratorService = GuestAdministratorVerificationService()
        statusTask = Task { [weak self] in
            while !Task.isCancelled {
                let action = self?.setupAction
                let refresh = self?.refreshAction
                let settings = self?.settingsForContact
                let unattendedReadiness = settings?.unattendedReadiness
                let session = execSession()
                self?.refreshMCP(session)
                let mcp = self?.xcodeMCP
                let shutdownSession = self?.shutdownSession
                let projectReport = self?.workspace.current()
                let computerName = shutdownSession == nil ? nil : self?.nameSync.reading
                let shutdownResult = self?.shutdownResult
                let administrator = self?.administratorService?.account
                let installed = self?.runningInstallation?.signingIdentity
                let build = self?.builds.installed
                let canUpdate = self?.canUpdate == true
                let (contact, additionalFiles) = await GuestSocketIO.perform {
                    var restartEvidence = GuestBoot.restartEvidence()
                    restartEvidence?.unattendedSettingsReady = unattendedReadiness
                    let contact = GuestStatusWire.probeHost(
                        workspace: projectReport,
                        details: GuestDetailsReporter.collect, setupAction: action,
                        restartEvidence: restartEvidence, refreshAction: refresh, execSession: session, xcodeMCP: mcp,
                        shutdownSession: shutdownSession, shutdownResult: shutdownResult,
                        administrator: administrator, sessionSettings: settings, computerName: computerName
                    ) {
                        guard let shutdownSession, let build, build.identity == installed else { return nil }
                        return .init(
                            session: shutdownSession, installed: build, offered: GuestInstall.signedSetupBuild(),
                            supportsUpdate: canUpdate, execSession: session, supportsInstallers: true,
                            supportsQueue: true, supportsXcodeSetup: true, supportsPackages: true,
                            supportsOnlineTools: true, supportsInstallerUpdate: true, supportsHomebrewSearch: true,
                            supportsSoftwareUpdates: true, supportsWorkspace: true)
                    }
                    return (contact, GuestDeveloperToolsJob.mountedAdditionalFilesDirectory() != nil)
                }
                guard let self else { return }
                let reachedHost = contact != nil
                if let request = contact?.workspace, request.session == self.shutdownSession {
                    workspace.receive(request) { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: $0.path) }
                } else if !reachedHost || shutdownSession != self.shutdownSession {
                    workspace.stop()
                }
                if let target = contact?.computerName, shutdownSession == self.shutdownSession {
                    nameSync.apply(target)
                }
                namesToReview = reachedHost && shutdownSession != nil ? nameSync.needsReview : nil
                needsLockReview = reachedHost && shutdownSession != nil && nameSync.needsLockReview(settingsForContact)
                if let shutdownSession, reachedHost,
                    nameSync.shouldPresentReview(session: shutdownSession, needsLock: needsLockReview)
                {
                    showJob()
                }
                if !reachedHost, connected { willOpenSessionSettings() }
                installers.updateSession(reachedHost ? shutdownSession : nil)
                connected = reachedHost
                if !reachedHost || administrator != administratorStatus?.account { administratorStatus = nil }
                if contact?.checkedAdministrator == true { administratorStatus = contact?.administrator }
                administratorEnrollment.receivedStatus(administratorStatus)
                if let request = contact?.shutdown { await receiveShutdown(request) }
                if let update = contact?.update, canUpdate, let offered = await GuestInstall.mountedBuild(),
                    canUpdateNow(update, offered: offered)
                {
                    do {
                        try await GuestInstall.reviewMountedBuild(offered, updateID: update.id)
                    } catch {
                        showUpdateFailure(error)
                    }
                }
                additionalFilesAvailable = additionalFiles
                if let migration = contact?.codexMigration { receiveCodexMigration(migration) }
                if let plan = contact?.setupPlan {
                    updateSetupPlan(plan)
                    restartPresentation.update(plan)
                    if (needsUnattendedReviewAfterRestart && unknownSessionSettingsReads >= 2)
                        || restartPresentation.shouldOpenSetup(plan, guestBoot: guestBoot, consoleUser: consoleUser)
                    {
                        presentSetupOnce(showJob)
                    }
                }
                if reachedHost, shutdownSession != nil, .now >= nextSessionSettingsCheck {
                    refreshSessionSettings()
                }
                if reachedHost, let shutdownSession, canInstallSoftware || installers.runningPackage {
                    installers.poll(session: shutdownSession, show: showJob)
                } else if !reachedHost {
                    installers.refreshInventory()
                }
                setupPresentation.updateConnection(reachedHost)
                loginStatus = SMAppService.mainApp.status
                do {
                    try await Task.sleep(for: .seconds(2))
                } catch {
                    return
                }
            }
        }
    }

    func recheckPermissions() {
        permissions = GuestPermissionStatus()
    }

    func keepCurrentCloneLock() {
        guard connected, shutdownSession != nil else { return }
        nameSync.keepCurrentLock(settingsForContact)
        needsLockReview = nameSync.needsLockReview(settingsForContact)
    }

    func applyNames(_ target: GuestComputerName) async {
        guard connected, !applyingNames, target == namesToReview, target == nameSync.needsReview,
            let session = shutdownSession
        else { return }
        applyingNames = true
        defer { applyingNames = false }
        let accepted = await Task.detached(priority: .userInitiated) {
            GuestNameSync.applyWithApproval(target)
        }.value
        guard shutdownSession == session, connected else { return }
        namesToReview = nameSync.needsReview
        if !accepted, namesToReview != nil {
            problem = "macOS did not apply the names. Check General → About and Sharing in Guest."
        }
    }

    func recordMCP(_ sample: GuestXcodeMCP?) {
        mcpCheck?.cancel()
        mcpCheck = nil
        xcodeMCP = sample
        mcpSampledAt = .now
        nextMCPCheck = .now + .seconds(12)
    }

    private var canUpdate: Bool {
        canInstallSoftware && setupPlan?.isComplete != false
    }

    private var canInstallSoftware: Bool {
        !installing && !requestingRestart && shutdownRequest == nil && codexMigration == nil
            && !administratorEnrollment.busy
            && !installers.busy
    }

    private func canUpdateNow(_ request: GuestUpdate.Request, offered: GuestBuild) -> Bool {
        guard canUpdate, let shutdownSession, let installed = builds.installed else { return false }
        return request.matches(
            .init(
                session: shutdownSession, installed: installed, offered: offered, supportsUpdate: true,
                supportsInstallerUpdate: true))
    }

    private func receiveShutdown(_ request: GuestShutdown.Request) async {
        guard shutdownRequest == nil, shutdownResult?.request != request, shutdownSession == request.session else {
            return
        }
        if installing || installers.busy || requestingRestart {
            shutdownResult = .init(request: request, outcome: .busy)
            return
        }
        shutdownRequest = request
        defer { shutdownRequest = nil }
        if installers.showingPicker || reviewingPermissions {
            installers.showingPicker = false
            reviewingPermissions = false
            try? await Task.sleep(for: .milliseconds(400))
            guard shutdownSession == request.session else {
                shutdownResult = .init(request: request, outcome: .failed)
                return
            }
        }
        let result = GuestShutdownAction.submit(.shutdown, session: request.session)
        shutdownResult = .init(request: request, outcome: result.outcome, canceled: result.canceled ? true : nil)
    }

    private func refreshMCP(_ session: GuestExecWire.Session?) {
        let expired = mcpSampledAt.map { $0.duration(to: .now) > .seconds(20) } ?? true
        if let sample = xcodeMCP, sample.session != session || expired {
            xcodeMCP = nil
            mcpSampledAt = nil
            nextMCPCheck = .now
        }
        guard let session, mcpCheck == nil, ContinuousClock.now >= nextMCPCheck else { return }
        nextMCPCheck = .now + .seconds(12)
        mcpCheck = Task { [weak self] in
            let sample = await Task.detached(priority: .utility) { GuestXcodeMCPProbe.read(session: session) }.value
            guard !Task.isCancelled else { return }
            self?.xcodeMCP = sample
            self?.mcpSampledAt = .now
            self?.mcpCheck = nil
        }
    }

    private func receiveCodexMigration(_ request: GuestCodexMigration.Request) {
        guard codexMigration == nil, handledCodexMigration != request.id,
            GuestCodexMigrationWorker.mountedRequest(request) == request
        else { return }
        codexMigration = Task { [weak self] in
            let claimed = await Task.detached(priority: .userInitiated) { GuestCodexMigrationWorker.run(request) }.value
            if claimed, !request.canRecover { self?.handledCodexMigration = request.id }
            self?.codexMigration = nil
        }
    }

    func restartVM() async {
        guard connected, let plan = setupPlan, plan.setupStepsComplete,
            let checkpoint = plan.refresh?.restart ?? plan.restart, !checkpoint.verified,
            let baseline = checkpoint.baselineGuestBoot, baseline == guestBoot,
            let expectedUser = checkpoint.baselineConsoleUser, expectedUser == consoleUser,
            plan.refresh?.tools == nil, canInstallSoftware, refreshAction == nil, let session = shutdownSession,
            session.guestBoot == baseline, session.user == expectedUser
        else { return }
        requestingRestart = true
        problem = nil
        defer { requestingRestart = false }
        switch GuestShutdownAction.submit(.restart, session: session).outcome {
        case .submitted, .unconfirmed:
            try? await Task.sleep(for: .seconds(15))
            if shutdownSession == session {
                problem = "Check macOS for unsaved changes or a prompt before trying again."
            }
        case .failed, .denied, .busy:
            problem = "Choose Apple menu → Restart in this VM to continue."
        }
    }

    func deferRestart() {
        guard let plan = setupPlan else { return }
        if plan.refresh == nil {
            restartPresentation.deferRestart(for: plan, guestBoot: guestBoot)
        } else {
            restartPresentation.deferRefresh(for: plan, guestBoot: guestBoot)
        }
        presentedSetup = true
    }

    func finalizeRefresh() {
        guard let plan = setupPlan, plan.refresh != nil, let bootID = plan.bootID,
            let guest = GuestBoot.restartEvidence(), let session = shutdownSession, refreshAction == nil,
            canInstallSoftware,
            plan.nextAction(
                connected: connected, additionalFilesAvailable: additionalFilesAvailable,
                adHocInstallInProgress: installers.busy,
                guestBoot: guestBoot, consoleUser: consoleUser) == .finalizeRefresh
        else { return }
        problem = nil
        refreshAction = .init(
            id: UUID(), planID: plan.id, bootID: bootID, kind: .finalize, guest: guest, session: session)
    }

    func markAdditionalFilesDone() {
        guard let setupPlan, setupPlan.additionalFilesMounted, additionalFilesAvailable,
            let bootID = setupPlan.bootID, setupPlan[.additionalFiles]?.status == .pending, setupAction == nil
        else { return }
        setupAction = .init(planID: setupPlan.id, bootID: bootID, kind: .additionalFilesDone)
    }

    private var settingsForContact: GuestSessionSettings? {
        guard sessionSettingsValid, var settings = sessionSettings else { return nil }
        if let readAt = sessionSettingsReadAt, ContinuousClock.now - readAt > .seconds(6) {
            settings.login = nil
        }
        return settings
    }

    func refreshSessionSettings() {
        guard sessionSettingsCheck == nil else { return }
        sessionSettingsGeneration += 1
        let generation = sessionSettingsGeneration
        nextSessionSettingsCheck = .now + .seconds(5)
        sessionSettingsCheck = Task { [weak self] in
            let settings = await GuestSessionSettingsReader.read()
            guard let self else { return }
            sessionSettingsCheck = nil
            guard !Task.isCancelled, generation == sessionSettingsGeneration else { return }
            sessionSettings = settings
            sessionSettingsReadAt = .now
            sessionSettingsValid = true
            unknownSessionSettingsReads = settings.unattendedReadiness == nil ? unknownSessionSettingsReads + 1 : 0
        }
    }

    func willOpenSessionSettings() {
        sessionSettingsGeneration += 1
        sessionSettingsValid = false
        nextSessionSettingsCheck = .now
    }

    func keepCurrentUnattendedSettings() {
        guard connected, setupAction == nil, let setupPlan, let bootID = setupPlan.bootID,
            setupPlan.setupStepsComplete, let consoleUser,
            setupPlan.restart?.baselineConsoleUser.map({ $0 == consoleUser }) ?? true,
            setupPlan.unattendedUse == .pending || needsUnattendedReviewAfterRestart
        else { return }
        setupAction = .init(planID: setupPlan.id, bootID: bootID, kind: .keepCurrentUnattendedSettings)
    }

    private func updateSetupPlan(_ plan: GuestSetupPlan) {
        setupPlan = plan
        if let action = setupAction {
            let acknowledged: Bool
            switch action.kind {
            case .additionalFilesDone: acknowledged = plan[.additionalFiles]?.status == .complete
            case .keepCurrentUnattendedSettings:
                acknowledged = plan.unattendedUse != .pending && !needsUnattendedReviewAfterRestart
            }
            if action.planID != plan.id || action.bootID != plan.bootID || acknowledged {
                setupAction = nil
            }
        }
        if let action = refreshAction,
            action.planID != plan.id || action.bootID != plan.bootID
                || action.kind == .finalize && plan.refresh?.verifiedGuest != action.guest
                || plan.refresh?.handledFinalizeID == action.id
        {
            refreshAction = nil
        }
    }

    func openAdditionalFiles() {
        problem = nil
        guard let folder = GuestDeveloperToolsJob.mountedAdditionalFilesDirectory() else {
            additionalFilesAvailable = false
            return
        }
        if !NSWorkspace.shared.open(folder) { problem = "Finder could not open Additional Files." }
    }

    func completeLauncherAction(openAtLogin: Bool) async -> Bool {
        guard !installing else { return false }
        installing = true
        problem = nil
        defer { installing = false }
        do {
            switch builds.action {
            case .install:
                try await GuestInstall.installAndOpen(openAtLogin: openAtLogin, replacing: nil)
            case .openInstalled:
                try await GuestInstall.openInstalled()
            case .replace:
                try await GuestInstall.installAndOpen(openAtLogin: false, replacing: builds.installed)
            }
            return true
        } catch {
            problem = error.localizedDescription
            return false
        }
    }

    func enableOpenAtLogin() {
        problem = nil
        do {
            if ![.enabled, .requiresApproval].contains(SMAppService.mainApp.status) {
                try SMAppService.mainApp.register()
            }
        } catch {
            problem = error.localizedDescription
        }
        loginStatus = SMAppService.mainApp.status
    }

    func uninstall() -> Bool {
        guard let runningInstallation else {
            problem = "Could not verify the running installation. Reopen AgentVM-Guest and try again."
            return false
        }
        guard !requestingRestart, codexMigration == nil, refreshAction == nil, !installers.busy else {
            problem = "Wait for the current setup operation to finish before uninstalling AgentVM-Guest."
            return false
        }
        passwordRequest.cancel()
        passwordRequest.clearClipboard()
        administratorEnrollment.cancel()
        problem = nil
        do {
            try GuestInstall.moveToTrash(runningInstallation)
            return true
        } catch {
            loginStatus = SMAppService.mainApp.status
            problem = error.localizedDescription
            return false
        }
    }

    func disableOpenAtLogin() {
        problem = nil
        do {
            try SMAppService.mainApp.unregister()
        } catch {
            problem = error.localizedDescription
        }
        loginStatus = SMAppService.mainApp.status
    }
}
