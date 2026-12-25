import CryptoKit
import Darwin
import Foundation
import LocalAuthentication
import Security
import Virtualization

struct VMAdministratorKeychain {
    typealias Warning = @Sendable (String) -> Void

    static func reportWarning(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }

    struct Credential: Codable, Sendable {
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

    struct Entry: Sendable {
        let credential: Credential
        let summary: Summary
        var generation: UUID? { summary.generation }
        fileprivate let data: Data
    }

    struct Summary: Equatable, Sendable {
        let username: String
        let generation: UUID?
        var accountID: UUID?
        var inherited = false
        var tag: Data?

        func matches(username: String, accountID: UUID?) -> Bool {
            self.username == username && (self.accountID == nil || self.accountID == accountID)
        }

        func matches(_ account: GuestAdministratorVerification.Account) -> Bool {
            matches(username: account.username, accountID: account.accountID)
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
            let store = VMAdministratorKeychain(target: target)
            guard try store.addIfAbsent(credential) else {
                throw AgentVMError("A password is already saved. Start the VM and verify the replacement in Manager.")
            }
        }

        // Called under publish.lock after the destination has its final identity.
        func inherit(from source: Subject, in library: VMLibrary, warn: Warning) {
            guard VMAdministratorKeychain.accessGroup != nil else { return }
            do {
                let original = VMAdministratorKeychain(target: try source.target(in: library))
                guard let entry = try original.entry(), let accountID = entry.summary.accountID else { return }
                if case .vm = source.item, entry.summary.inherited { return }
                let destination = VMAdministratorKeychain(target: try target(in: library))
                guard try destination.addIfAbsent(entry.credential, accountID: accountID, inherited: true) else {
                    throw Failure.changed
                }
            } catch {
                warn("Created “\(name)”, but couldn’t copy the saved administrator. \(error.localizedDescription)")
            }
        }

        func forget(in library: VMLibrary, expectedTarget: Target, expected: Summary) throws {
            let catalog = try VMFileLock(at: library.root.appending(path: "publish.lock"))
            defer { catalog.release() }
            guard try target(in: library) == expectedTarget else { throw Failure.changed }
            let store = VMAdministratorKeychain(target: expectedTarget)
            guard try store.summary() == expected else { throw Failure.changed }
            try store.forget()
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
            case .changed: "The VM, guest session or saved entry changed. Reopen its administrator settings."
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
        try summary()?.username
    }

    func summary() throws -> Summary? {
        var selection = try query()
        selection[kSecReturnAttributes as String] = true
        guard let value = try matching(selection) else { return nil }
        guard let attributes = value as? [String: Any] else { throw Failure.invalid }
        return try Self.summary(attributes)
    }

    func read() throws -> Credential? {
        try entry()?.credential
    }

    func entry() throws -> Entry? {
        var selection = try query()
        selection[kSecReturnAttributes as String] = true
        selection[kSecReturnData as String] = true
        guard let value = try matching(selection) else { return nil }
        guard let attributes = value as? [String: Any],
            let data = attributes[kSecValueData as String] as? Data, data.count <= 4096,
            let entry = try? JSONDecoder().decode(Credential.self, from: data),
            let credential = try? Credential(username: entry.username, password: entry.password),
            attributes[kSecAttrLabel as String] as? String == credential.username
        else {
            throw Failure.invalid
        }
        return Entry(credential: credential, summary: try Self.summary(attributes), data: data)
    }

    private static func summary(_ attributes: [String: Any]) throws -> Summary {
        guard let username = attributes[kSecAttrLabel as String] as? String else { throw Failure.invalid }
        guard let value = attributes[kSecAttrGeneric as String] else {
            return Summary(username: username, generation: nil)
        }
        guard let data = value as? Data else { throw Failure.invalid }
        let fields = String(decoding: data, as: UTF8.self).components(separatedBy: ":")
        guard let generation = UUID(uuidString: fields[0]) else { throw Failure.invalid }
        if fields.count == 1 { return Summary(username: username, generation: generation, tag: data) }
        guard fields.count == 3, let accountID = UUID(uuidString: fields[1]),
            fields[2] == "verified" || fields[2] == "inherited"
        else {
            throw Failure.invalid
        }
        return Summary(
            username: username, generation: generation, accountID: accountID, inherited: fields[2] == "inherited",
            tag: data)
    }

    private func values(
        for credential: Credential, accountID: UUID? = nil, inherited: Bool = false
    ) throws -> [String: Any] {
        var tag = UUID().uuidString
        if let accountID {
            tag += ":\(accountID.uuidString):\(inherited ? "inherited" : "verified")"
        }
        return [
            kSecValueData as String: try JSONEncoder().encode(credential),
            kSecAttrLabel as String: credential.username,
            kSecAttrGeneric as String: Data(tag.utf8),
        ]
    }

    func replace(
        _ credential: Credential, ifCurrent previous: Entry?, accountID: UUID? = nil, inherited: Bool = false
    ) throws {
        guard let previous else {
            guard try addIfAbsent(credential, accountID: accountID, inherited: inherited) else {
                throw Failure.changed
            }
            return
        }
        guard try isCurrent(previous) else { throw Failure.changed }
        var selection = try query()
        selection[kSecAttrGeneric as String] = previous.summary.tag
        let status = SecItemUpdate(
            selection as CFDictionary,
            try values(for: credential, accountID: accountID, inherited: inherited) as CFDictionary)
        if status == errSecItemNotFound { throw Failure.changed }
        try Self.check(status)
    }

    func isCurrent(_ previous: Entry?) throws -> Bool {
        let current = try entry()
        return current?.summary == previous?.summary && current?.data == previous?.data
    }

    func save(_ credential: Credential) throws {
        let selection = try query()
        let values = try values(for: credential)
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

    func addIfAbsent(_ credential: Credential, accountID: UUID? = nil, inherited: Bool = false) throws -> Bool {
        var item = try query().merging(values(for: credential, accountID: accountID, inherited: inherited)) {
            _, value in value
        }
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
