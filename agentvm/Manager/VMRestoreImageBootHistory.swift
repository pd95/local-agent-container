import Darwin
import Foundation

@MainActor
struct VMRestoreImageBootHistory {
    struct Host: Codable, Equatable {
        let model: String
        let chip: String
        let build: String
        let version: String

        static func current() throws -> Self {
            let version = ProcessInfo.processInfo.operatingSystemVersion
            let release = "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
            return try Self(
                model: systemValue("hw.model"), chip: systemValue("machdep.cpu.brand_string"),
                build: systemValue("kern.osversion"), version: release)
        }

        var description: String { "\(chip) (\(model)), host build \(build)" }

        private static func systemValue(_ name: String) throws -> String {
            var value = [CChar](repeating: 0, count: 128)
            var size = value.count
            guard sysctlbyname(name, &value, &size, nil, 0) == 0 else {
                throw AgentVMError("Could not read the host property \(name).")
            }
            return String(decoding: value.prefix(while: { $0 != 0 }).map(UInt8.init(bitPattern:)), as: UTF8.self)
        }
    }

    struct Receipt: Codable, Equatable {
        let image: VMRestoreImageCatalog.Key
        let host: Host
        let observedAt: Date

        var detail: String {
            let date = observedAt.formatted(date: .abbreviated, time: .omitted)
            return "Reached Setup Assistant on \(date). Host macOS \(host.version) (\(host.build))."
        }
    }

    let domain: String

    init(domain: String = "local.agentctl.AgentVM.Manager.RestoreImageBootHistory") {
        self.domain = domain
    }

    func receipts() -> [VMRestoreImageCatalog.Key: Receipt] {
        guard synchronize(),
            let values = CFPreferencesCopyMultiple(
                nil, domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost) as? [String: Data]
        else { return [:] }
        var receipts: [VMRestoreImageCatalog.Key: Receipt] = [:]
        for (key, data) in values {
            if let receipt = try? PropertyListDecoder().decode(Receipt.self, from: data),
                key == preferenceKey(receipt.image)
            {
                receipts[receipt.image] = receipt
            }
        }
        return receipts
    }

    func record(_ receipt: Receipt) throws {
        guard synchronize() else { throw AgentVMError("Could not open the boot history for this Mac.") }
        let key = preferenceKey(receipt.image) as CFString
        if let data = CFPreferencesCopyValue(
            key, domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost) as? Data,
            let existing = try? PropertyListDecoder().decode(Receipt.self, from: data),
            existing.image == receipt.image, existing.observedAt >= receipt.observedAt
        {
            return
        }
        let data = try PropertyListEncoder().encode(receipt)
        CFPreferencesSetValue(
            key, data as CFData, domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
        guard synchronize() else { throw AgentVMError("Could not save the boot history for this Mac.") }
    }

    private func preferenceKey(_ image: VMRestoreImageCatalog.Key) -> String {
        "boot-\(image.major).\(image.minor).\(image.patch)-\(image.build)"
    }

    private func synchronize() -> Bool {
        CFPreferencesSynchronize(domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
    }
}
