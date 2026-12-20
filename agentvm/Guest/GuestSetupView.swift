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
                installedSetup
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

    private var installedSetup: some View {
        let plan = state.setupPlan
        let report = state.developerTools.report
        let adHocJob = report.flatMap { plan?.toolJobID == $0.jobID ? nil : $0 }
        let nextAction = plan?.nextAction(
            connected: state.connected, additionalFilesAvailable: state.additionalFilesAvailable,
            adHocInstallInProgress: adHocJob?.phase.isFinished == false)
        return Group {
            Text(state.connected ? "Connected to AgentVM" : "Waiting for AgentVM")
            Divider()
            if let nextAction {
                GuestSetupNextStep(
                    action: nextAction, confirmingFiles: state.setupAction != nil,
                    openXcode: openXcode, openFiles: state.openAdditionalFiles,
                    markFilesDone: state.markAdditionalFilesDone)
                Divider()
            }
            if let adHocJob {
                VMDeveloperToolsStatus(report: adHocJob, hasGuestConnection: state.connected)
                if nextAction != .openXcode,
                    adHocJob.results.contains(where: { $0.tool == .xcode && $0.needsFirstLaunch == true })
                {
                    Button("Open Xcode", action: openXcode)
                }
                Divider()
            }
            if let plan { GuestSetupChecklist(plan: plan, presentation: .guided(nextAction)) }
            if plan?.isComplete != false {
                if plan != nil { Divider() }
                GuestDeveloperToolsSection(
                    report: report,
                    offersManualInstall: !state.developerTools.hasManagedJob && !state.additionalFilesAvailable)
            }
            if state.additionalFilesAvailable, nextAction != .additionalFiles {
                Button("Open Additional Files", systemImage: "folder", action: state.openAdditionalFiles)
            }
        }
    }

    private func openXcode() {
        NSWorkspace.shared.open(GuestSetupXcode.application)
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
