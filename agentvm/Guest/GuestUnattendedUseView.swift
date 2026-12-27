import AppKit
import ApplicationServices
import CoreGraphics
import SwiftUI

struct GuestPermissionGuide: View {
    let openSettings: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var accessibility = false
    @State private var screenCapture = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Guest Permissions").font(.title2.bold())
            Text("Choose only the access you need in this VM. Guest Commands and Remote Login are separate.")
            permission(
                "Accessibility", status: accessibility ? "Allowed" : "Not allowed",
                detail: "Controls other apps through their accessible controls.")
            permission(
                "Screen Recording", status: screenCapture ? "Allowed" : "Not allowed",
                detail: "Captures the guest desktop and app windows.")
            permission(
                "Full Disk Access", status: "Check in Settings",
                detail: "Allows access to protected files. Enable it only for the app that needs those files.")
            permission(
                "Automation", status: "Per app",
                detail: "For shutdown and restart, check AgentVM-Guest → System Events.")
            Text(
                "These checks cover AgentVM-Guest.app. Its command and installer workers run from the same app. "
                    + "Check the actual command or helper separately. Access can differ."
            )
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Open Privacy & Security…", action: openSettings)
                Button("Recheck", action: check)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 400)
        .onAppear(perform: check)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            check()
        }
    }

    private func check() {
        accessibility = AXIsProcessTrusted()
        screenCapture = CGPreflightScreenCaptureAccess()
    }

    private func permission(_ title: String, status: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                Text(status).foregroundStyle(.secondary)
            }
            Text(detail).fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct GuestUnattendedUseView: View {
    let settings: GuestSessionSettings
    let openSystemSettings: (GuestSessionSettings.SettingsPane?) -> Void
    var keepCurrentSettings: (() -> Void)?
    var saving = false

    var body: some View {
        VMStatusSection(title: "Unattended Use") {
            check(
                "Automatic macOS Login", status: settings.automaticLogin.text,
                ready: settings.automaticLogin == .thisUser,
                guidance: "In Users & Groups, choose this guest account under Automatically log in as.")
            check(
                "Lock Screen Password", status: settings.idleLockPassword.text,
                ready: settings.idleLockPassword == .never,
                guidance: "In Lock Screen, set Require password after screen saver begins "
                    + "or display is turned off to Never.")
            if settings.automaticLogin != .thisUser {
                open(.usersAndGroups)
            }
            if settings.idleLockPassword != .never {
                open(.lockScreen)
            }
            if let keepCurrentSettings {
                Button("Keep Current Settings", action: keepCurrentSettings)
                    .disabled(saving)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func open(_ pane: GuestSessionSettings.SettingsPane) -> some View {
        Button(pane.buttonTitle, systemImage: "gear") { openSystemSettings(pane) }
    }

    private func check(_ title: String, status: String, ready: Bool, guidance: String) -> some View {
        SetupStatusRow(
            marker: ready ? .complete : .pending, title: title, value: status, detail: ready ? nil : guidance)
    }
}
