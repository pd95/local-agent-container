import Darwin
import Foundation

enum GuestBoot {
    static let id: UUID? = {
        var bytes = [CChar](repeating: 0, count: 64)
        var length = bytes.count
        guard sysctlbyname("kern.bootsessionuuid", &bytes, &length, nil, 0) == 0 else { return nil }
        let value = String(decoding: bytes.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        return UUID(uuidString: value)
    }()

    static var consoleUser: UInt32? {
        let uid = geteuid()
        var console = stat()
        return uid != 0 && stat("/dev/console", &console) == 0 && console.st_uid == uid ? uid : nil
    }

    static func restartEvidence() -> GuestSetupPlan.RestartEvidence? {
        guard let id, let consoleUser else { return nil }
        return .init(guestBoot: id, consoleUser: consoleUser, guestSystem: GuestDetailsReporter.system)
    }
}
