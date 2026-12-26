import Darwin
import Foundation
import OpenDirectory

enum GuestAdministratorValidation {
    enum VerificationFailure {
        case credentialsInvalid, nodeUnavailable, accountUnavailable, accountMissing
        case userMismatch, verificationUnavailable

        enum Stage { case node, account, password }

        static func classify(_ error: NSError, at stage: Stage) -> Self {
            if stage == .node { return .nodeUnavailable }
            if error.domain == ODFrameworkErrorDomain {
                switch error.code {
                case Int(kODErrorRecordNoLongerExists.rawValue), Int(kODErrorCredentialsAccountNotFound.rawValue):
                    return .accountMissing
                case Int(kODErrorCredentialsInvalid.rawValue) where stage == .password:
                    return .credentialsInvalid
                default: break
                }
            }
            return stage == .account ? .accountUnavailable : .verificationUnavailable
        }

        static func checkUser(_ value: String?, expected: uid_t, console: uid_t?) -> Self? {
            guard let value, let uid = uid_t(value) else { return .accountUnavailable }
            return uid != 0 && uid == expected && uid == console ? nil : .userMismatch
        }
    }

    static func supportsPassword(_ password: String) -> Bool {
        !password.isEmpty && password.utf8.count <= 256 && !password.contains("\0")
            && !password.contains("\n") && !password.contains("\r")
    }
}
