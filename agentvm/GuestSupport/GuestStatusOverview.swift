import SwiftUI

struct GuestStatusOverview: View {
    let settings: GuestSessionSettings
    let showUnattendedUse: Bool
    let offersSettings: Bool
    let guestBuild: GuestBuild?
    let openSystemSettings: (GuestSessionSettings.SettingsPane) -> Void
    var recheck: (() -> Void)?

    var body: some View {
        VMStatusSection(title: "Status Overview") {
            VStack(spacing: 0) {
                if showUnattendedUse {
                    row(
                        "Automatic macOS Login", symbol: "person.crop.circle",
                        value: settings.automaticLogin.text, available: settings.automaticLogin != .unavailable)
                    separator
                    row(
                        "Lock Screen Password", symbol: "lock",
                        value: settings.idleLockPassword.text, available: settings.idleLockPassword != .unavailable)
                    separator
                }
                row(
                    "Screen Saver Starts", symbol: "sparkles",
                    value: GuestSessionSettings.idleTimerText(seconds: settings.screenSaverStarts),
                    available: settings.screenSaverStarts != nil)
                separator
                row(
                    "Display Turns Off", symbol: "display",
                    value: GuestSessionSettings.idleTimerText(seconds: settings.displayTurnsOff),
                    available: settings.displayTurnsOff != nil)
                separator
                row(
                    "AgentVM-Guest Version", symbol: "macwindow",
                    value: guestBuild?.label ?? "Unavailable", available: guestBuild != nil)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 3)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))

            if showUnattendedUse, offersSettings {
                if let recheck {
                    Button("Recheck Settings", systemImage: "arrow.clockwise", action: recheck)
                }
                if settings.idleLockPassword == .unavailable {
                    Button(GuestSessionSettings.SettingsPane.lockScreen.buttonTitle, systemImage: "gear") {
                        openSystemSettings(.lockScreen)
                    }
                }
                ForEach(settings.settingsPanesToReview, id: \.self) { pane in
                    Button(pane.buttonTitle, systemImage: "gear") { openSystemSettings(pane) }
                }
            }
        }
    }

    private var separator: some View {
        Divider()
            .accessibilityHidden(true)
    }

    private func row(_ title: String, symbol: String, value: String, available: Bool) -> some View {
        SetupStatusRow(marker: .information(symbol), title: title, value: value, valueIsPrimary: available)
            .padding(.vertical, 6)
    }
}
