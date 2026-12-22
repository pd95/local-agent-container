import CryptoKit
import Darwin
import Foundation
import LocalAuthentication
import Security
import Virtualization

struct VMAdministratorKeychain {
    struct Credential: Codable {
        let username: String
        let password: String

        init(username: String, password: String) throws {
            let username = username.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !username.isEmpty, username.utf8.count <= 255,
                !username.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                !password.isEmpty, password.utf8.count <= VMGuestProvisioning.maximumPasswordBytes,
                !password.contains("\0"), !password.contains("\n"), !password.contains("\r")
            else { throw AgentVMError("Enter a guest account name and a valid password.") }
            self.username = username
            self.password = password
        }
    }

    enum Target: Hashable, Sendable {
        case vm(UUID, machineIdentifier: String)
        case baseRevision(UUID)

        static func vm(_ id: UUID, machineIdentity: Data) throws -> Self {
            guard VZMacMachineIdentifier(dataRepresentation: machineIdentity) != nil else {
                throw AgentVMError("The VM’s saved identity is invalid.")
            }
            let digest = SHA256.hash(data: machineIdentity).map { String(format: "%02x", $0) }.joined()
            return .vm(id, machineIdentifier: digest)
        }

        var scope: String {
            switch self {
            case .vm: "vm"
            case .baseRevision: "base-revision"
            }
        }

        var account: String {
            switch self {
            case .vm(let id, let machineIdentifier): "\(id.uuidString).\(machineIdentifier)"
            case .baseRevision(let id): id.uuidString
            }
        }
    }

    struct Subject: Hashable, Sendable {
        enum Item: Hashable, Sendable {
            case vm(UUID)
            case baseRevision(UUID)
        }

        let item: Item
        let name: String
        var suggestedUsername = ""

        init(vm: VMRecord) {
            item = .vm(vm.id)
            name = vm.name
            suggestedUsername = vm.guestAccount?.username ?? ""
        }

        init(base: VMBaseRevision) {
            item = .baseRevision(base.id)
            name = "\(base.name) · \(base.revisionTitle)"
        }

        func target(
            in library: VMLibrary, matching expected: VMRecord? = nil,
            directoryIdentity: VMBaseTest.Directory? = nil
        ) throws -> Target {
            let directory =
                switch item {
                case .vm(let id): library.instance(id)
                case .baseRevision(let id): VMBaseStore(library: library).directory(id)
                }
            try library.requireOwnedDirectory(directory.deletingLastPathComponent())
            return try target(at: directory, matching: expected, directoryIdentity: directoryIdentity)
        }

        func target(
            at directory: URL, matching expected: VMRecord? = nil, directoryIdentity: VMBaseTest.Directory? = nil
        ) throws -> Target {
            let parent = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard parent >= 0 else { throw Failure.changed }
            defer { close(parent) }
            var info = stat()
            guard fstat(parent, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0,
                directoryIdentity.map({ $0.device == info.st_dev && $0.inode == info.st_ino }) ?? true
            else { throw Failure.changed }
            switch item {
            case .vm(let id):
                let record = try JSONDecoder().decode(
                    VMRecord.self, from: readOwned("vm.json", in: parent, limit: 1024 * 1024))
                guard record.id == id, record.temporaryTest != true, expected.map({ $0 == record }) ?? true else {
                    throw AgentVMError("This VM is no longer available for saved credentials.")
                }
                let identity = try readOwned("identity", in: parent, limit: 4096)
                return try .vm(id, machineIdentity: identity)
            case .baseRevision(let id):
                let revision = try JSONDecoder().decode(
                    VMBaseRevision.self, from: readOwned("base.json", in: parent, limit: 65536))
                guard revision.id == id else { throw Failure.changed }
                return .baseRevision(id)
            }
        }

        func save(
            _ credential: Credential, in library: VMLibrary, matching expected: VMRecord? = nil,
            expectedTarget: Target? = nil
        ) throws {
            let catalog = try VMFileLock(at: library.root.appending(path: "publish.lock"))
            defer { catalog.release() }
            let target = try target(in: library, matching: expected)
            guard expectedTarget == nil || expectedTarget == target else { throw Failure.changed }
            try VMAdministratorKeychain(target: target).save(credential)
        }

        private func readOwned(_ name: String, in parent: Int32, limit: Int) throws -> Data {
            let descriptor = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard descriptor >= 0 else { throw Failure.changed }
            let input = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? input.close() }
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG,
                info.st_mode & 0o022 == 0, info.st_size > 0, info.st_size <= limit,
                let data = try input.read(upToCount: limit + 1), data.count == info.st_size
            else { throw Failure.changed }
            return data
        }
    }

    enum Failure: LocalizedError {
        case signing, unavailable, missing, invalid, changed
        case operation(OSStatus)

        var errorDescription: String? {
            switch self {
            case .signing: "This AgentVM build needs Mac Keychain signing to access saved guest credentials."
            case .unavailable: "Unlock the Mac Keychain and try again."
            case .missing: "This item has no saved administrator password."
            case .invalid: "The saved administrator entry is unreadable. Update it to continue."
            case .changed: "The VM or base revision changed. Reopen its administrator settings."
            case .operation(let status): "The Mac Keychain operation failed (\(status))."
            }
        }
    }

    private static let service = "local.agentctl.agentvm.manager.guest-administrator"
    private let target: Target
    private let service: String

    init(target: Target) { self.init(target: target, service: Self.service) }

    init(target: Target, service: String) {
        self.target = target
        self.service = service
    }

    // The reference app used its own application identifier as its private Keychain access group.
    static var accessGroup: String? {
        guard let bundleID = Bundle.main.bundleIdentifier,
            let task = SecTaskCreateFromSelf(nil),
            let group = SecTaskCopyValueForEntitlement(task, "com.apple.application-identifier" as CFString, nil)
                as? String,
            group.hasSuffix(".\(bundleID)"),
            let groups = SecTaskCopyValueForEntitlement(task, "keychain-access-groups" as CFString, nil) as? [String],
            groups == [group]
        else { return nil }
        return group
    }

    func savedUsername() throws -> String? {
        var selection = try query()
        selection[kSecReturnAttributes as String] = true
        guard let value = try matching(selection) else { return nil }
        guard let attributes = value as? [String: Any], let name = attributes[kSecAttrLabel as String] as? String else {
            throw Failure.invalid
        }
        return name
    }

    func read() throws -> Credential? {
        var selection = try query()
        selection[kSecReturnData as String] = true
        guard let value = try matching(selection) else { return nil }
        guard let data = value as? Data, data.count <= 4096,
            let entry = try? JSONDecoder().decode(Credential.self, from: data),
            let credential = try? Credential(username: entry.username, password: entry.password)
        else {
            throw Failure.invalid
        }
        return credential
    }

    func save(_ credential: Credential) throws {
        let selection = try query()
        let values: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(credential),
            kSecAttrLabel as String: credential.username,
        ]
        let status = SecItemUpdate(selection as CFDictionary, values as CFDictionary)
        if status != errSecItemNotFound {
            try Self.check(status)
            return
        }
        var item = selection.merging(values) { _, value in value }
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let inserted = SecItemAdd(item as CFDictionary, nil)
        if inserted == errSecDuplicateItem {
            try Self.check(SecItemUpdate(selection as CFDictionary, values as CFDictionary))
        } else {
            try Self.check(inserted)
        }
    }

    func forget() throws {
        let status = try SecItemDelete(query() as CFDictionary)
        if status != errSecItemNotFound { try Self.check(status) }
    }

    func addIfAbsent(_ credential: Credential) throws -> Bool {
        var item = try query()
        item[kSecValueData as String] = try JSONEncoder().encode(credential)
        item[kSecAttrLabel as String] = credential.username
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem { return false }
        try Self.check(status)
        return true
    }

    private func matching(_ selection: [String: Any]) throws -> CFTypeRef? {
        var value: CFTypeRef?
        let status = SecItemCopyMatching(selection as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        try Self.check(status)
        guard let value else { throw Failure.invalid }
        return value
    }

    private func query() throws -> [String: Any] {
        guard let group = Self.accessGroup else { throw Failure.signing }
        let context = LAContext()
        context.interactionNotAllowed = true
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "\(service).\(target.scope)",
            kSecAttrAccount as String: target.account,
            kSecAttrAccessGroup as String: group,
            kSecAttrSynchronizable as String: false,
            kSecUseDataProtectionKeychain as String: true,
            kSecUseAuthenticationContext as String: context,
        ]
    }

    private static func check(_ status: OSStatus) throws {
        switch status {
        case errSecSuccess: return
        case errSecMissingEntitlement: throw Failure.signing
        case errSecInteractionNotAllowed, errSecNotAvailable: throw Failure.unavailable
        default: throw Failure.operation(status)
        }
    }

    @MainActor
    static func approveDisclosure(
        for name: String, reason: String? = nil, context: LAContext = LAContext()
    ) async throws -> Bool {
        do {
            return try await context.evaluatePolicy(
                .deviceOwnerAuthentication, localizedReason: reason ?? "Show the saved guest password for \(name).")
        } catch let error as LAError {
            switch error.code {
            case .userCancel, .appCancel, .systemCancel: return false
            default: throw Failure.unavailable
            }
        }
    }
}
