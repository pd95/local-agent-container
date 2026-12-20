import AppKit
import SwiftUI

struct GuestUnattendedUseView: View {
    let settings: GuestSessionSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Unattended Use").font(.headline)
            check(
                "Automatic macOS Login", status: settings.automaticLogin.text,
                ready: settings.automaticLogin == .thisUser,
                guidance: "In Users & Groups, choose this guest account under Automatically log in as.")
            check(
                "Lock Screen Password", status: settings.idleLockPassword.text,
                ready: settings.idleLockPassword == .never,
                guidance: "In Lock Screen, set Require password after screen saver begins "
                    + "or display is turned off to Never.")
            if settings.automaticLogin != .thisUser || settings.idleLockPassword != .never {
                Button("Open System Settings", systemImage: "gear") {
                    openSystemSettings()
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func openSystemSettings() {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.systempreferences") {
            NSWorkspace.shared.open(url)
        }
    }

    private func check(_ title: String, status: String, ready: Bool, guidance: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: ready ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(ready ? Color.green : Color.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                LabeledContent(title, value: status)
                if !ready { Text(guidance).font(.callout).foregroundStyle(.secondary) }
            }
        }
    }
}
