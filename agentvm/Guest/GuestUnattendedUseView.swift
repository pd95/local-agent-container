import SwiftUI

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
