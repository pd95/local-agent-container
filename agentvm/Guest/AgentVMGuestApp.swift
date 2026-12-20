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
        if state.opensSetupOnLaunch { showSetup() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSetup()
        return false
    }

    func showSetup() {
        if setupWindow == nil {
            let controller = NSHostingController(rootView: GuestSetupView(state: state))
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
    let developerTools = GuestDeveloperToolsController()
    @ObservationIgnored private var statusTask: Task<Void, Never>?
    @ObservationIgnored private var setupPresentation = GuestSetupPresentation(installed: GuestInstall.isInstalled)

    var isInstalled: Bool { GuestInstall.isInstalled }
    var opensSetupOnLaunch: Bool { setupPresentation.opensOnLaunch }

    func setupWindowDidAppear() {
        setupPresentation.windowDidAppear()
    }

    func startStatusUpdates(showJob: @escaping @MainActor () -> Void) {
        guard statusTask == nil else { return }
        statusTask = Task { [weak self] in
            while !Task.isCancelled {
                let report = self?.developerTools.report
                let (contact, additionalFiles) = await GuestSocketIO.perform {
                    let contact = GuestStatusWire.probeHost(
                        details: GuestDetailsReporter.collect, developerTools: report)
                    return (contact, GuestDeveloperToolsJob.mountedAdditionalFilesDirectory() != nil)
                }
                guard let self else { return }
                let reachedHost = contact != nil
                connected = reachedHost
                additionalFilesAvailable = additionalFiles
                if let job = contact?.developerToolsID, developerTools.receive(job) { showJob() }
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
