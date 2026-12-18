import AppKit
import ServiceManagement
import SwiftUI

@main
struct AgentVMGuestApp: App {
    @NSApplicationDelegateAdaptor(GuestAppDelegate.self) private var delegate

    var body: some Scene {
        Window("Set Up AgentVM-Guest", id: "setup") {
            GuestSetupView(state: delegate.state)
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(delegate.state.isInstalled ? .suppressed : .presented)
        .restorationBehavior(.disabled)

        MenuBarExtra("AgentVM-Guest", systemImage: "macwindow") {
            GuestMenu(state: delegate.state)
        }
    }
}

@MainActor
final class GuestAppDelegate: NSObject, NSApplicationDelegate {
    let state = GuestAppState()

    func applicationDidFinishLaunching(_ notification: Notification) {
        if state.isInstalled {
            state.startStatusUpdates()
            if CommandLine.arguments.contains("--open-at-login") {
                state.enableOpenAtLogin()
            }
        } else {
            NSApp.activate()
        }
    }
}

@MainActor
@Observable
final class GuestAppState {
    private(set) var connected = false
    private(set) var installing = false
    private(set) var loginStatus = SMAppService.mainApp.status
    private(set) var problem: String?
    @ObservationIgnored private var statusTask: Task<Void, Never>?

    var isInstalled: Bool { GuestInstall.isInstalled }

    func startStatusUpdates() {
        guard statusTask == nil else { return }
        statusTask = Task { [weak self] in
            while !Task.isCancelled {
                let reachedHost = await GuestStatusWire.withSocketIO { GuestStatusWire.probeHost() }
                guard let self else { return }
                connected = reachedHost
                loginStatus = SMAppService.mainApp.status
                do {
                    try await Task.sleep(for: .seconds(2))
                } catch {
                    return
                }
            }
        }
    }

    func install(openAtLogin: Bool) async {
        guard !installing else { return }
        installing = true
        problem = nil
        defer { installing = false }
        do {
            try await GuestInstall.installAndOpen(openAtLogin: openAtLogin)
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
