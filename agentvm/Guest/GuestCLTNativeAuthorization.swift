import AppKit
import Carbon
import OpenDirectory
import Security

@MainActor
enum GuestCLTNativeAuthorization {
    enum Outcome {
        case executed(NSAppleEventDescriptor)
        case unavailable
        case rejected
        case uncertain
    }

    static func run(command: String, username: String, password: String) -> Outcome {
        // Verify the local account before native authorization can run the installer.
        do {
            let node = try ODNode(session: .default(), type: UInt32(kODNodeTypeLocalNodes))
            let user = try node.record(withRecordType: kODRecordTypeUsers, name: username, attributes: nil)
            try user.verifyPassword(password)
        } catch let error as NSError {
            switch error.code {
            case Int(kODErrorCredentialsInvalid.rawValue), Int(kODErrorRecordNoLongerExists.rawValue): return .rejected
            default: return .unavailable
            }
        }
        let source = """
            on installclt(shellCommand, accountName, accountPassword)
                with timeout of 3800 seconds
                    return do shell script shellCommand user name accountName password accountPassword ¬
                        with administrator privileges without altering line endings
                end timeout
            end installclt
            """
        guard let script = NSAppleScript(source: source), script.compileAndReturnError(nil) else { return .unavailable }
        let input = NSAppleEventDescriptor.list()
        input.insert(NSAppleEventDescriptor(string: command), at: 1)
        input.insert(NSAppleEventDescriptor(string: username), at: 2)
        input.insert(NSAppleEventDescriptor(string: password), at: 3)
        let event = NSAppleEventDescriptor(
            eventClass: AEEventClass(kASAppleScriptSuite), eventID: AEEventID(kASSubroutineEvent),
            targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(NSAppleEventDescriptor(string: "installclt"), forKeyword: AEKeyword(keyASSubroutineName))
        event.setParam(input, forKeyword: AEKeyword(keyDirectObject))
        var error: NSDictionary?
        let result = script.executeAppleEvent(event, error: &error)
        guard let error else { return .executed(result) }
        if (error[NSAppleScript.errorNumber] as? NSNumber)?.int32Value == errAuthorizationDenied { return .rejected }
        // The diagnostic may contain handler arguments. Keep it in this process and never publish it.
        return .uncertain
    }
}
