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
                Divider()
                if let plan = state.setupPlan {
                    GuestSetupChecklist(plan: plan)
                    if plan[.xcode]?.status == .firstLaunch {
                        Button("Open Xcode") { NSWorkspace.shared.open(GuestSetupXcode.application) }
                    }
                    if plan.steps.contains(where: { $0.status == .paused }) {
                        Text("Open this VM in Manager to review or retry setup.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Divider()
                }
                if let report = state.developerTools.report, state.setupPlan?.toolJobID != report.jobID {
                    VMDeveloperToolsStatus(report: report, hasGuestConnection: state.connected)
                    if report.results.contains(where: { $0.tool == .xcode && $0.needsFirstLaunch == true }) {
                        Button("Open Xcode") { NSWorkspace.shared.open(URL(filePath: "/Applications/Xcode.app")) }
                    }
                    Divider()
                }
                GuestDeveloperToolsSection(
                    report: state.developerTools.report,
                    offersManualInstall: !state.developerTools.hasManagedJob && !state.additionalFilesAvailable
                        && state.setupPlan?.isComplete != false)
                if state.additionalFilesAvailable {
                    HStack {
                        Button("Open Additional Files", systemImage: "folder", action: state.openAdditionalFiles)
                        if let plan = state.setupPlan, plan.additionalFilesMounted,
                            plan[.additionalFiles]?.status == .pending
                        {
                            Button("Mark Done", action: state.markAdditionalFilesDone)
                                .disabled(!state.connected || state.setupAction != nil)
                        }
                    }
                }
            } else {
                Text(setupMessage)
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
                    Button(GuestInstall.mayUpdate ? "Update & Connect" : "Install & Connect") {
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

    private var setupMessage: String {
        if GuestInstall.mayUpdate { return "Update AgentVM-Guest using the copy supplied by Manager." }
        return "Install AgentVM-Guest for this macOS user. It runs in the menu bar and connects to AgentVM Manager."
    }
}

struct GuestMenu: View {
    let state: GuestAppState
    let showSetup: () -> Void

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
            Button("Open AgentVM-Guest…", action: showSetup)
        } else {
            Button("Set Up AgentVM-Guest…", action: showSetup)
        }
        Divider()
        Button("Quit AgentVM-Guest") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}
