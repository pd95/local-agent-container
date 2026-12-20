import AppKit
import ServiceManagement
import SwiftUI

struct GuestSetupView: View {
    let state: GuestAppState
    let close: () -> Void
    @State private var openAtLogin = false
    @State private var sessionSettings = GuestSessionSettings()
    @State private var settingsRefresh = 0
    @State private var contentHeight: CGFloat = 440
    @State private var headerHeight: CGFloat = 64
    @State private var collapsedToolJob: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
                    if height > 0 { headerHeight = height }
                }
            if state.isInstalled {
                ScrollView {
                    content
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
                            if height > 0 { contentHeight = height }
                        }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: min(contentHeight, maximumContentHeight))
            } else {
                content
            }
        }
        .frame(width: 400)
        .ignoresSafeArea(.container, edges: .top)
        .task(id: settingsRefresh) {
            guard state.isInstalled else { return }
            let settings = await GuestSessionSettingsReader.read()
            if !Task.isCancelled { sessionSettings = settings }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            settingsRefresh += 1
        }
    }

    private var maximumContentHeight: CGFloat {
        max(180, (NSScreen.main?.visibleFrame.height ?? 560) - headerHeight - 44)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(windowHeading)
                .font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
            if state.isInstalled {
                Text(state.connected ? "Connected to AgentVM" : "Waiting for AgentVM")
                    .foregroundStyle(.secondary)
            }
            if state.updateConfirmed {
                HStack(spacing: 5) {
                    SetupStatusMarker.complete
                    Text("AgentVM-Guest updated")
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 42, alignment: .leading)
        .padding(.vertical, 7)
        .padding(.trailing, 24)
        .contentShape(Rectangle())
        .gesture(WindowDragGesture())
        .allowsWindowActivationEvents(true)
        .padding(.leading, 76)
    }

    private var windowHeading: String {
        if state.isInstalled { return "AgentVM-Guest" }
        return GuestInstall.mayUpdate ? "Update AgentVM-Guest" : "Set Up AgentVM-Guest"
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 16) {
            if state.isInstalled {
                installedSetup
            } else {
                Text(setupMessage)
                    .fixedSize(horizontal: false, vertical: true)
                if !GuestInstall.mayUpdate {
                    Toggle("Open at Login", isOn: $openAtLogin)
                }
            }
            if let problem = state.problem {
                Text(problem).foregroundStyle(.red)
            }
            if !state.isInstalled {
                if state.installing {
                    ProgressView(GuestInstall.mayUpdate ? "Updating AgentVM-Guest…" : "Installing AgentVM-Guest…")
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
        .padding(.horizontal, 24)
        .padding(.top, 10)
        .padding(.bottom, 24)
    }

    private var installedSetup: some View {
        let plan = state.setupPlan
        let report = state.developerTools.report
        let adHocJob = report.flatMap { plan?.toolJobID == $0.jobID ? nil : $0 }
        let nextAction = plan?.nextAction(
            connected: state.connected, additionalFilesAvailable: state.additionalFilesAvailable,
            adHocInstallInProgress: adHocJob?.phase.isFinished == false,
            guestBoot: state.guestBoot, consoleUser: state.consoleUser)
        return Group {
            if nextAction == .restart {
                GuestUnattendedUseView(settings: sessionSettings, openSystemSettings: openSystemSettings)
                Divider()
            }
            if let nextAction {
                GuestSetupNextStep(
                    action: nextAction, confirmingFiles: state.setupAction != nil,
                    openXcode: openXcode, openFiles: state.openAdditionalFiles,
                    markFilesDone: state.markAdditionalFilesDone, requestingRestart: state.requestingRestart,
                    opensAtLogin: state.loginStatus == .enabled, restart: requestRestart, later: deferRestart)
                Divider()
            }
            if let adHocJob {
                VMDeveloperToolsStatus(
                    report: adHocJob, hasGuestConnection: state.connected, isCurrent: true, audience: .guest,
                    isExpanded: Binding(
                        get: { collapsedToolJob != adHocJob.jobID },
                        set: { collapsedToolJob = $0 ? nil : adHocJob.jobID }))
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
            Divider()
            GuestStatusOverview(
                settings: sessionSettings, showUnattendedUse: nextAction != .restart,
                offersSettings: plan?.isComplete != false
            ) { pane in
                openSystemSettings(pane)
            }
        }
    }

    private func openXcode() {
        NSWorkspace.shared.open(GuestSetupXcode.application)
    }

    private func openSystemSettings(_ pane: GuestSessionSettings.SettingsPane?) {
        let workspace = NSWorkspace.shared
        guard let app = workspace.urlForApplication(withBundleIdentifier: "com.apple.systempreferences") else {
            return
        }
        guard let url = pane?.url else {
            workspace.open(app)
            return
        }
        Task {
            do {
                _ = try await workspace.open([url], withApplicationAt: app, configuration: .init())
            } catch {
                workspace.open(app)
            }
        }
    }

    private func requestRestart() {
        Task { await state.restartVM() }
    }

    private func deferRestart() {
        state.deferRestart()
        close()
    }

    private var setupMessage: String {
        if GuestInstall.mayUpdate {
            return "Update the installed copy. Your Open at Login preference is preserved."
        }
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
