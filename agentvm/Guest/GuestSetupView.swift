import AppKit
import SwiftUI

struct GuestSetupView: View {
    private enum Section { case passwordRequest }

    @Bindable var state: GuestAppState
    let close: () -> Void
    @State private var openAtLogin = false
    @State private var settingsRefresh = 0
    @State private var contentHeight: CGFloat = 440
    @State private var headerHeight: CGFloat = 64
    @State private var showsAdministratorEnrollment = false
    @State private var updatingAdministrator: GuestAdministratorVerification.Status?
    @State private var confirmingUninstall = false
    @AppStorage("guestSetup.deferredPermissions") private var deferredPermissions = false
    @AppStorage("guestSetup.administratorEnrollmentDeferred") private var deferredAdministratorPlan = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
                    if height > 0 { headerHeight = height }
                }
            if state.isInstalled {
                ScrollViewReader { scroll in
                    ScrollView {
                        content
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
                                if height > 0 { contentHeight = height }
                            }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(height: min(contentHeight, maximumContentHeight))
                    .task(id: state.passwordRequestPresentation) {
                        if state.passwordRequestPresentation != 0 {
                            scroll.scrollTo(Section.passwordRequest, anchor: .bottom)
                        }
                    }
                }
            } else {
                content
            }
        }
        .frame(width: 400)
        .ignoresSafeArea(.container, edges: .top)
        .task(id: settingsRefresh) {
            guard state.isInstalled else { return }
            state.refreshSessionSettings()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            settingsRefresh += 1
            state.recheckPermissions()
        }
        .sheet(isPresented: $showsAdministratorEnrollment) {
            if let plan = state.setupPlan {
                GuestAdministratorEnrollmentSheet(enrollment: state.administratorEnrollment, plan: plan)
            }
        }
        .sheet(isPresented: $state.reviewingPermissions) {
            GuestPermissionGuide(
                openSettings: { openSystemSettings($0) }, status: state.permissions,
                recheck: state.recheckPermissions)
        }
        .sheet(
            isPresented: Binding(
                get: { updatingAdministrator != nil }, set: { if !$0 { updatingAdministrator = nil } })
        ) {
            if let status = updatingAdministrator {
                GuestAdministratorEnrollmentSheet(enrollment: state.administratorEnrollment, status: status)
            }
        }
        .alert("Uninstall AgentVM-Guest?", isPresented: $confirmingUninstall) {
            Button("Cancel", role: .cancel) {}
            Button("Move to Trash", role: .destructive) {
                if state.uninstall() { NSApp.terminate(nil) }
            }
        } message: {
            Text("This moves the installed app to Trash and turns off Open at Login. Reinstall from AgentVM Setup.")
        }
    }

    private var maximumContentHeight: CGFloat {
        max(180, (NSScreen.main?.visibleFrame.height ?? 560) - headerHeight - 44)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(state.windowTitle)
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

    private var content: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let build = state.availableBuild {
                Text("AgentVM Setup has a different build of AgentVM-Guest.")
                buildRow("Available", build: build)
                HStack {
                    Button("Later", action: state.dismissUpdate)
                    Spacer()
                    Button("Review Build…") { Task { await state.reviewUpdate() } }
                }
                Divider()
            }
            if state.updateConfirmed {
                Text("To use vm exec or vm codex again, shut down the VM and start it with Guest Commands enabled.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            if state.isInstalled {
                installedSetup
            } else {
                launcher
            }
            if let problem = state.problem {
                Text(problem).foregroundStyle(.red)
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 10)
        .padding(.bottom, 24)
    }

    private var launcher: some View {
        let builds = state.builds
        let action = builds.action
        return Group {
            VStack(alignment: .leading, spacing: 6) {
                buildRow(builds.hasInstallation ? "Opened Copy" : "Version", build: builds.opened)
                if builds.hasInstallation {
                    buildRow("Installed", build: builds.installed)
                }
            }
            Text(launcherMessage)
                .fixedSize(horizontal: false, vertical: true)
            if action == .install {
                Toggle("Open at Login", isOn: $openAtLogin)
                    .disabled(state.installing)
            }
            if state.installing {
                ProgressView(launcherProgress)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { NSApp.terminate(nil) }
                    .keyboardShortcut(.cancelAction)
                Button(launcherButton) {
                    Task {
                        if await state.completeLauncherAction(openAtLogin: openAtLogin) {
                            NSApp.terminate(nil)
                        }
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
            .disabled(state.installing)
        }
    }

    private func buildRow(_ title: String, build: GuestBuild?) -> some View {
        StatusValueLayout {
            Text(title)
        } value: {
            Text(build?.label ?? "Unavailable")
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .help(build?.details ?? "Build information unavailable")
        }
        .accessibilityElement(children: .combine)
    }

    private var launcherMessage: String {
        switch state.builds.action {
        case .install:
            "Install AgentVM-Guest for this macOS user. It runs in the menu bar and connects to AgentVM Manager."
        case .openInstalled:
            if state.builds.matchesInstallation {
                "This build is already installed."
            } else if !state.builds.isFromSetupShare {
                "To replace the installed copy, open AgentVM-Guest from AgentVM Setup."
            } else if let opened = state.builds.opened, let installed = state.builds.installed,
                !installed.needsUpdate(from: opened)
            {
                "Both builds use the same Guest code. Open the installed app to connect."
            } else {
                "Could not verify both builds. You can open the installed copy."
            }
        case .replace:
            """
            Replace the installed build with this copy. Your Open at Login preference is preserved.

            If you use vm exec or vm codex, replacing AgentVM-Guest ends command access for this run. \
            Shut down the VM and start it with Guest Commands enabled to reconnect.
            """
        }
    }

    private var launcherButton: String {
        switch state.builds.action {
        case .install: "Install & Connect"
        case .openInstalled: "Open Installed App"
        case .replace: "Replace & Connect"
        }
    }

    private var launcherProgress: String {
        switch state.builds.action {
        case .install: "Installing AgentVM-Guest…"
        case .openInstalled: "Opening AgentVM-Guest…"
        case .replace: "Replacing AgentVM-Guest…"
        }
    }

    private var installedSetup: some View {
        let plan = state.setupPlan
        let sessionSettings = state.sessionSettings ?? GuestSessionSettings()
        let nextAction = plan?.nextAction(
            connected: state.connected, additionalFilesAvailable: state.additionalFilesAvailable,
            adHocInstallInProgress: state.installers.busy,
            guestBoot: state.guestBoot, consoleUser: state.consoleUser)
        let showEnrollment = plan?.offersAdministratorEnrollment == true && state.connected
        let showOptionalStep =
            showEnrollment && nextAction == .restart
            && deferredAdministratorPlan != plan?.id.uuidString
        let reviewUnattendedUse = nextAction == .unattendedUse || state.needsUnattendedReviewAfterRestart
        let showLegacyUnattendedUse = nextAction == .restart && plan?.refresh == nil && plan?.unattendedUse == nil
        return Group {
            if state.needsLockReview {
                VMStatusSection(title: "Lock Screen Password") {
                    Text("The source used Never. This clone requires a password immediately.")
                    Text(
                        "Choose Never in Lock Screen, enter your Guest account password and confirm. "
                            + "The VM may then wake without a password."
                    )
                    .foregroundStyle(.secondary)
                    HStack {
                        Button("Open Lock Screen…") { openSystemSettings(.lockScreen) }
                        Button("Keep Current Settings") { state.keepCurrentCloneLock() }
                    }
                }
                Divider()
            }
            if reviewUnattendedUse || showLegacyUnattendedUse {
                unattendedUse(settings: sessionSettings, canKeepCurrentSettings: reviewUnattendedUse)
                Divider()
            }
            if !deferredPermissions, reviewUnattendedUse || nextAction == .restart || plan == nil {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Optional Guest Permissions").font(.headline)
                    Text("Review Accessibility, Automation, Screen Recording and Full Disk Access in this VM.")
                        .foregroundStyle(.secondary)
                    HStack {
                        Button("Review Permissions…") { state.reviewingPermissions = true }
                        Button("Skip for Now") { deferredPermissions = true }
                    }
                }
                Divider()
            }
            if let names = state.namesToReview {
                VMStatusSection(title: "Guest Names") {
                    Text("Computer Name: \(names.computer)")
                    Text("Bonjour: \(names.local).local")
                    Text("macOS may ask for approval to apply these names in this VM.")
                        .foregroundStyle(.secondary)
                    Button("Apply Names…") { Task { await state.applyNames(names) } }
                        .disabled(state.applyingNames)
                }
                Divider()
            }
            if showOptionalStep, let plan {
                VStack(alignment: .leading, spacing: 7) {
                    Text("Save Administrator Password on Mac").font(.headline)
                    HStack {
                        Button("Save Password…") { showsAdministratorEnrollment = true }
                        Button("Skip for Now") { deferredAdministratorPlan = plan.id.uuidString }
                    }
                }
                Divider()
            }
            if let nextAction, !reviewUnattendedUse {
                GuestSetupNextStep(
                    action: nextAction, confirmingFiles: state.setupAction != nil,
                    openFiles: state.openAdditionalFiles,
                    markFilesDone: state.markAdditionalFilesDone, requestingRestart: state.requestingRestart,
                    opensAtLogin: state.loginStatus == .enabled,
                    signsInAutomatically: sessionSettings.automaticLogin == .thisUser, restart: requestRestart,
                    later: deferRestart,
                    refresh: plan?.refresh, openSoftwareUpdate: { openSystemSettings(.softwareUpdate) },
                    sendingFinalize: state.refreshAction?.kind == .finalize,
                    finalize: state.finalizeRefresh)
                Divider()
            }
            if let plan { GuestSetupChecklist(plan: plan, presentation: .guided(nextAction)) }
            if plan?.isComplete != false || plan?[.software] != nil || plan?.refresh != nil {
                if plan != nil { Divider() }
                GuestDeveloperToolsSection(
                    installers: state.installers, session: state.connected ? state.shutdownSession : nil,
                    openSoftwareUpdate: { openSystemSettings(.softwareUpdate) })
            }
            if state.additionalFilesAvailable, nextAction != .additionalFiles {
                Button("Open Additional Files", systemImage: "folder", action: state.openAdditionalFiles)
            }
            Divider()
            GuestStatusOverview(
                settings: sessionSettings, showUnattendedUse: !reviewUnattendedUse && !showLegacyUnattendedUse,
                offersSettings: plan?.isComplete != false, guestBuild: state.builds.opened,
                openSystemSettings: { openSystemSettings($0) }, recheck: { settingsRefresh += 1 })
            if deferredPermissions || (plan != nil && !reviewUnattendedUse && nextAction != .restart) {
                Button("Review Guest Permissions…") { state.reviewingPermissions = true }
                    .buttonStyle(.link)
            }
            if let status = state.administratorStatus, status.saved {
                let enrollment = state.administratorEnrollment
                let message = enrollment.checking?.matchesEntry(status) == true ? enrollment.checkMessage : nil
                HStack {
                    Text(status.canVerify ? status.result?.title ?? "Not checked this session" : "Unable to check")
                    Spacer()
                    Button("Recheck") { state.administratorEnrollment.requestCheck(status) }
                    Button("Update…") {
                        state.administratorEnrollment.cancel()
                        updatingAdministrator = status
                    }
                }
                .disabled(enrollment.busy || !state.connected || !status.canVerify)
                if let message, message != status.result?.title {
                    Text(message).foregroundStyle(.secondary)
                }
                if enrollment.busy, enrollment.checking != nil {
                    Button("Cancel", action: enrollment.cancel)
                }
            }
            GuestPasswordRequestView(
                controller: state.passwordRequest,
                connected: state.connected && state.administratorStatus?.saved == true
            )
            .id(Section.passwordRequest)
            if showEnrollment, !showOptionalStep {
                Button("Save Administrator Password on Mac…") { showsAdministratorEnrollment = true }
            }
            Divider()
            Button("Uninstall AgentVM-Guest…") { confirmingUninstall = true }
        }
    }

    private func unattendedUse(
        settings: GuestSessionSettings, canKeepCurrentSettings: Bool
    ) -> GuestUnattendedUseView {
        let offersKeepCurrentSettings = canKeepCurrentSettings && settings.unattendedReadiness != true
        let keepCurrentSettings: (() -> Void)? =
            offersKeepCurrentSettings ? { state.keepCurrentUnattendedSettings() } : nil
        return GuestUnattendedUseView(
            settings: settings, openSystemSettings: openSystemSettings, keepCurrentSettings: keepCurrentSettings,
            saving: state.setupAction != nil)
    }

    private func openSystemSettings(_ pane: GuestSessionSettings.SettingsPane?) {
        let workspace = NSWorkspace.shared
        guard let app = workspace.urlForApplication(withBundleIdentifier: "com.apple.systempreferences") else {
            return
        }
        state.willOpenSessionSettings()
        guard let url = pane?.url else {
            workspace.open(app)
            return
        }
        Task {
            do {
                _ = try await workspace.open([url], withApplicationAt: app, configuration: .init())
            } catch {
                if pane == .accessibility, let privacy = GuestSessionSettings.SettingsPane.privacy.url,
                    workspace.open(privacy)
                {
                    return
                }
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
}
