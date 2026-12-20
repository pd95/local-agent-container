import AppKit
import Dispatch
import ServiceManagement
import SwiftUI

@main
enum AgentVMGuestEntry {
    @MainActor
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.first == "--private-guest-setup" {
            Task { await GuestSSHBootstrap.run(Array(arguments.dropFirst())) }
            dispatchMain()
        }
        if let mode = arguments.first,
            [GuestDeveloperToolsWorker.authorizeArgument, GuestDeveloperToolsWorker.installArgument].contains(mode)
        {
            GuestDeveloperToolsWorker.run(arguments)
        }
        AgentVMGuestApp.main()
    }
}

struct AgentVMGuestApp: App {
    @NSApplicationDelegateAdaptor(GuestAppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra("AgentVM-Guest", systemImage: "macwindow") {
            GuestMenu(state: delegate.state, showSetup: delegate.showSetup)
        }
    }
}

@MainActor
final class GuestAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let state = GuestAppState()
    private var setupWindow: NSWindow?
    private var clipboardService: GuestClipboardService?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if state.isInstalled {
            state.startStatusUpdates { [weak self] in self?.showSetup() }
            clipboardService = GuestClipboardService()
            if CommandLine.arguments.contains("--open-at-login") {
                state.enableOpenAtLogin()
            }
        }
        if state.opensSetupOnLaunch { state.presentSetupOnce(showSetup) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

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
            window.title = state.isInstalled ? "AgentVM-Guest" : "Set Up AgentVM-Guest"
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.isReleasedWhenClosed = false
            window.isRestorable = false
            window.delegate = self
            window.center()
            setupWindow = window
        }
        NSApp.activate()
        setupWindow?.makeKeyAndOrderFront(nil)
        setupWindow?.orderFrontRegardless()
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
}

@MainActor
@Observable
final class GuestAppState {
    private(set) var connected = false
    private(set) var installing = false
    private(set) var loginStatus = SMAppService.mainApp.status
    private(set) var problem: String?
    private(set) var additionalFilesAvailable = false
    private(set) var setupPlan: GuestSetupPlan?
    private(set) var setupAction: GuestSetupPlan.Action?
    private(set) var requestingRestart = false
    let developerTools = GuestDeveloperToolsController()
    @ObservationIgnored private var statusTask: Task<Void, Never>?
    @ObservationIgnored private var setupPresentation = GuestSetupPresentation(installed: GuestInstall.isInstalled)
    @ObservationIgnored private var presentedSetup = false
    @ObservationIgnored private let restartPresentation = GuestRestartPresentation()
    @ObservationIgnored private var nextXcodeCheck = ContinuousClock.now
    @ObservationIgnored private var xcodeCheck: Task<Void, Never>?

    var isInstalled: Bool { GuestInstall.isInstalled }
    var guestBoot: UUID? { GuestBoot.id }
    var consoleUser: UInt32? { GuestBoot.restartEvidence()?.consoleUser }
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

    func startStatusUpdates(showJob: @escaping @MainActor () -> Void) {
        guard statusTask == nil else { return }
        statusTask = Task { [weak self] in
            while !Task.isCancelled {
                let report = self?.developerTools.report
                let action = self?.setupAction
                let (contact, additionalFiles) = await GuestSocketIO.perform {
                    let contact = GuestStatusWire.probeHost(
                        details: GuestDetailsReporter.collect, developerTools: report, setupAction: action,
                        restartEvidence: GuestBoot.restartEvidence())
                    return (contact, GuestDeveloperToolsJob.mountedAdditionalFilesDirectory() != nil)
                }
                guard let self else { return }
                let reachedHost = contact != nil
                connected = reachedHost
                additionalFilesAvailable = additionalFiles
                if let plan = contact?.setupPlan {
                    updateSetupPlan(plan)
                    restartPresentation.update(plan)
                    if restartPresentation.shouldOpenSetup(plan, guestBoot: guestBoot, consoleUser: consoleUser) {
                        presentSetupOnce(showJob)
                    }
                }
                if let job = contact?.developerToolsID, developerTools.receive(job) {
                    presentSetupOnce(showJob)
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

    func restartVM() async {
        guard connected, let plan = setupPlan, plan.setupStepsComplete, plan.restart?.verified == false,
            let baseline = plan.restart?.baselineGuestBoot, baseline == guestBoot,
            let expectedUser = plan.restart?.baselineConsoleUser, expectedUser == consoleUser, !requestingRestart
        else { return }
        requestingRestart = true
        problem = nil
        defer { requestingRestart = false }
        do {
            try await GuestRestartDialog.show()
        } catch {
            problem = "Choose Apple menu → Restart in this VM to finish setup."
        }
    }

    func deferRestart() {
        guard let plan = setupPlan else { return }
        restartPresentation.deferRestart(for: plan, guestBoot: guestBoot)
        presentedSetup = true
    }

    func markAdditionalFilesDone() {
        guard let setupPlan, setupPlan.additionalFilesMounted, additionalFilesAvailable,
            let bootID = setupPlan.bootID, setupPlan[.additionalFiles]?.status == .pending, setupAction == nil
        else { return }
        setupAction = .init(planID: setupPlan.id, bootID: bootID, kind: .additionalFilesDone)
    }

    private func updateSetupPlan(_ plan: GuestSetupPlan) {
        setupPlan = plan
        if let action = setupAction {
            let step: GuestSetupPlan.Step = action.kind == .additionalFilesDone ? .additionalFiles : .xcode
            if action.planID != plan.id || action.bootID != plan.bootID || plan[step]?.status == .complete {
                setupAction = nil
            }
        }
        guard let step = plan[.xcode], step.status == .firstLaunch, let bootID = plan.bootID,
            setupAction == nil, xcodeCheck == nil, ContinuousClock.now >= nextXcodeCheck
        else { return }
        nextXcodeCheck = .now + .seconds(15)
        xcodeCheck = Task { [weak self] in
            let ready = await GuestSetupXcode.isReady(step)
            guard let self else { return }
            xcodeCheck = nil
            guard ready, setupAction == nil, setupPlan?.id == plan.id, setupPlan?.bootID == bootID,
                setupPlan?[.xcode] == step
            else { return }
            setupAction = .init(planID: plan.id, bootID: bootID, kind: .xcodeReady)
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

    func install(openAtLogin: Bool) async {
        guard !installing else { return }
        installing = true
        problem = nil
        defer { installing = false }
        do {
            try await GuestInstall.installAndOpen(openAtLogin: openAtLogin, replaceExisting: GuestInstall.mayUpdate)
            NSApp.terminate(nil)
        } catch {
            problem = error.localizedDescription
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
