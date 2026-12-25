import AppKit
import Carbon
import OpenDirectory
import Security

@MainActor
enum GuestCLTNativeAuthorization {
    enum Outcome {
        case executed(NSAppleEventDescriptor)
        case unavailable
        case verificationFailed(GuestCLTAuthorization.VerificationFailure)
        case authorizationDenied
        case uncertain
    }

    static func run(
        command: String, username: String, password: String, expectedUser: uid_t, timeout: Int = 3800
    ) -> Outcome {
        // Verify the local account before native authorization can run the installer.
        var stage = GuestCLTAuthorization.VerificationFailure.Stage.node
        do {
            let node = try ODNode(session: .default(), type: UInt32(kODNodeTypeLocalNodes))
            stage = .account
            let user = try node.record(withRecordType: kODRecordTypeUsers, name: username, attributes: nil)
            let uid = try user.values(forAttribute: kODAttributeTypeUniqueID).first as? String
            if let failure = GuestCLTAuthorization.VerificationFailure.checkUser(
                uid, expected: expectedUser, console: GuestBoot.consoleUser)
            {
                return .verificationFailed(failure)
            }
            stage = .password
            try user.verifyPassword(password)
        } catch let error as NSError {
            return .verificationFailed(.classify(error, at: stage))
        }
        let source = """
            on installclt(shellCommand, accountName, accountPassword)
                with timeout of \(timeout) seconds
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
        guard GuestBoot.consoleUser == expectedUser else { return .verificationFailed(.userMismatch) }
        let result = script.executeAppleEvent(event, error: &error)
        guard let error else { return .executed(result) }
        if (error[NSAppleScript.errorNumber] as? NSNumber)?.int32Value == errAuthorizationDenied {
            return .authorizationDenied
        }
        // The diagnostic may contain handler arguments. Keep it in this process and never publish it.
        return .uncertain
    }
}
