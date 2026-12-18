import AppKit
import ServiceManagement
import SwiftUI

struct GuestSetupView: View {
    let state: GuestAppState
    @State private var openAtLogin = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("AgentVM-Guest").font(.title2.bold())
            if state.isInstalled {
                Text(state.connected ? "Connected to AgentVM" : "Waiting for AgentVM")
            } else {
                Text(
                    "Install AgentVM-Guest for this macOS user. It runs in the menu bar and connects to AgentVM Manager."
                )
                Toggle("Open at login", isOn: $openAtLogin)
            }
            if let problem = state.problem {
                Text(problem).foregroundStyle(.red)
            }
            if !state.isInstalled {
                if state.installing {
                    ProgressView("Installing AgentVM-Guest…")
                }
                HStack {
                    Spacer()
                    Button("Cancel", role: .cancel) { NSApp.terminate(nil) }
                        .keyboardShortcut(.cancelAction)
                    Button("Install & Connect") {
                        Task { await state.install(openAtLogin: openAtLogin) }
                    }
                    .keyboardShortcut(.defaultAction)
                }
                .disabled(state.installing)
            }
        }
        .padding(24)
        .frame(width: 400)
    }
}

struct GuestMenu: View {
    let state: GuestAppState
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if state.isInstalled {
            Text(state.connected ? "Connected to AgentVM" : "Waiting for AgentVM")
            Divider()
            switch state.loginStatus {
            case .enabled:
                Button("Stop Opening at Login", action: state.disableOpenAtLogin)
            case .requiresApproval:
                Text("Open at Login needs approval")
                Button("Open Login Items Settings", action: SMAppService.openSystemSettingsLoginItems)
            default:
                Button("Open at Login", action: state.enableOpenAtLogin)
            }
            if state.problem != nil {
                Button("Show Details…", action: showSetup)
            }
        } else {
            Button("Set Up AgentVM-Guest…", action: showSetup)
        }
        Divider()
        Button("Quit AgentVM-Guest") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }

    private func showSetup() {
        openWindow(id: "setup")
        NSApp.activate()
    }
}
