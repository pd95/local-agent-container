import Carbon
import Foundation

enum GuestRestartDialog {
    static func show() async throws {
        try await Task.detached(priority: .userInitiated) {
            let target = NSAppleEventDescriptor(bundleIdentifier: "com.apple.loginwindow")
            let event = NSAppleEventDescriptor(
                eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEShowRestartDialog),
                targetDescriptor: target, returnID: AEReturnID(kAutoGenerateReturnID),
                transactionID: AETransactionID(kAnyTransactionID))
            let reply = try event.sendEvent(options: .defaultOptions, timeout: 5)
            if let error = reply.paramDescriptor(forKeyword: AEKeyword(keyErrorNumber))?.int32Value, error != 0 {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(error))
            }
        }.value
    }
}
