import Foundation

struct GuestSetupPresentation {
    private static let completionKey = "initialGuestSetupCompleted"

    let opensOnLaunch: Bool
    private let installed: Bool
    private let preferences: UserDefaults
    private var windowPresented = false
    private var hostAcknowledged = false

    init(installed: Bool, preferences: UserDefaults = .standard) {
        self.installed = installed
        self.preferences = preferences
        opensOnLaunch = !installed || !preferences.bool(forKey: Self.completionKey)
    }

    mutating func windowDidAppear() {
        windowPresented = true
        finishIfReady()
    }

    mutating func updateConnection(_ connected: Bool) {
        guard connected, !hostAcknowledged else { return }
        hostAcknowledged = true
        finishIfReady()
    }

    private func finishIfReady() {
        guard installed, opensOnLaunch, windowPresented, hostAcknowledged,
            !preferences.bool(forKey: Self.completionKey)
        else { return }
        preferences.set(true, forKey: Self.completionKey)
    }
}
