import Darwin
import Foundation
import OpenDirectory

enum GuestLocalAdministrator {
    enum Verification: Sendable { case accepted, incorrect, notAdministrator, unavailable }

    static func verify(username: String, uid: uid_t, password: String) -> Verification {
        guard uid != 0, GuestCLTAuthorization.supportsPassword(password) else { return .incorrect }
        do {
            let node = try ODNode(session: .default(), type: UInt32(kODNodeTypeLocalNodes))
            let record = try node.record(withRecordType: kODRecordTypeUsers, name: username, attributes: nil)
            guard let value = try record.values(forAttribute: kODAttributeTypeUniqueID).first as? String,
                UInt32(value) == uid
            else { return .unavailable }
            let administrators = try node.record(
                withRecordType: kODRecordTypeGroups,
                name: "admin",
                attributes: nil
            )
            do {
                try administrators.isMemberRecord(record)
            } catch {
                return .notAdministrator
            }
            try record.verifyPassword(password)
            return .accepted
        } catch let error as NSError {
            switch error.code {
            case Int(kODErrorCredentialsInvalid.rawValue), Int(kODErrorRecordNoLongerExists.rawValue): return .incorrect
            default: return .unavailable
            }
        }
    }
}
