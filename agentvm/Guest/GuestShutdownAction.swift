import Foundation

@MainActor
enum GuestShutdownAction {
    enum Action: String {
        case shutdown = "shut down"
        case restart
    }

    static func submit(_ action: Action, session: GuestShutdown.Session) -> GuestShutdown.Outcome {
        // System Events can be launched on demand. A permission preflight can report it as absent.
        let source = #"""
            with timeout of 5 seconds
                tell application "System Events" to \#(action.rawValue)
            end timeout
            """#
        guard let script = NSAppleScript(source: source) else { return .failed }
        guard GuestBoot.id == session.guestBoot, GuestBoot.consoleUser == session.user else {
            return .failed
        }
        var error: NSDictionary?
        _ = script.executeAndReturnError(&error)
        guard let error else { return .submitted }
        return switch (error[NSAppleScript.errorNumber] as? NSNumber)?.int32Value {
        case -1743, -1744: .denied
        case -128, -600: .failed
        default: .unconfirmed
        }
    }
}
