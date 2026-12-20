import SwiftUI

struct GuestStatusOverview: View {
    let settings: GuestSessionSettings
    let showUnattendedUse: Bool
    let offersSettings: Bool
    let openSystemSettings: (GuestSessionSettings.SettingsPane) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Status Overview").font(.headline).accessibilityAddTraits(.isHeader)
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
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 3)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))

            if showUnattendedUse, offersSettings {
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
        let valueText = Text(value).foregroundStyle(available ? .primary : .secondary)
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol)
                .foregroundStyle(.secondary)
                .frame(width: 18)
                .accessibilityHidden(true)
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    Text(title).fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 12)
                    valueText.fixedSize(horizontal: true, vertical: false)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                    valueText
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(value)
    }
}
