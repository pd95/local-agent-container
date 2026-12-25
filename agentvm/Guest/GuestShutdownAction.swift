import Foundation

@MainActor
enum GuestShutdownAction {
    static func submit(_ request: GuestShutdown.Request) -> GuestShutdown.Outcome {
        // System Events can be launched on demand. A permission preflight can report it as absent.
        let source = #"""
            with timeout of 5 seconds
                tell application "System Events" to shut down
            end timeout
            """#
        guard let script = NSAppleScript(source: source) else { return .failed }
        guard GuestBoot.id == request.session.guestBoot, GuestBoot.consoleUser == request.session.user else {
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
