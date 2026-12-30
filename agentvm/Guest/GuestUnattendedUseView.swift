import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import SwiftUI

struct GuestPermissionStatus {
    let accessibility = AXIsProcessTrusted()
    let screenCapture = CGPreflightScreenCaptureAccess()
}

struct GuestPermissionGuide: View {
    let openSettings: () -> Void
    let status: GuestPermissionStatus
    let recheck: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Guest Permissions").font(.title2.bold())
            Text("Running AgentVM-Guest.app · Guest Commands remain separate.")
            permission(
                "Accessibility", status: status.accessibility ? "Allowed" : "Not allowed",
                detail: "Control other apps. If no prompt appears, check Accessibility in Privacy & Security.")
            if !status.accessibility {
                Button("Request Accessibility…") {
                    let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
                    _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
                    recheck()
                }
            }
            permission(
                "Screen Recording", status: status.screenCapture ? "Allowed" : "Not allowed",
                detail: "If no prompt appears, check Screen & System Audio Recording. Reopen Guest if asked.")
            if !status.screenCapture {
                Button("Request Screen Recording…") {
                    _ = CGRequestScreenCaptureAccess()
                    recheck()
                }
            }
            permission(
                "Full Disk Access", status: "Check in Settings",
                detail: "For protected files, check AgentVM-Guest or the specific helper in Privacy & Security.")
            permission(
                "Automation", status: "Per app",
                detail: "For shutdown and restart, check AgentVM-Guest → System Events.")
            Text(
                "Enable only the requested permission for the app that needs it. If absent, continue without it. "
                    + "Command access: Not checked. Review each helper separately."
            )
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Open Privacy & Security…", action: openSettings)
                Button("Recheck", action: recheck)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 400)
        .onAppear(perform: recheck)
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
