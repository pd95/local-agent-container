import Foundation

@MainActor
enum GuestShutdownAction {
    enum Action: String {
        case shutdown = "shut down"
        case restart
    }

    static func submit(
        _ action: Action, session: GuestShutdown.Session
    ) -> (outcome: GuestShutdown.Outcome, canceled: Bool) {
        // System Events can be launched on demand. A permission preflight can report it as absent.
        let source = #"""
            with timeout of 5 seconds
                tell application "System Events" to \#(action.rawValue)
            end timeout
            """#
        guard let script = NSAppleScript(source: source) else { return (.failed, false) }
        guard GuestBoot.id == session.guestBoot, GuestBoot.consoleUser == session.user else {
            return (.failed, false)
        }
        var error: NSDictionary?
        _ = script.executeAndReturnError(&error)
        guard let error else { return (.submitted, false) }
        return switch (error[NSAppleScript.errorNumber] as? NSNumber)?.int32Value {
        case -1743, -1744: (.denied, false)
        case -128: (.failed, true)
        case -600: (.failed, false)
        default: (.unconfirmed, false)
        }
    }
}
