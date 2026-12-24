import Darwin
import Foundation
import LocalAuthentication
import Security

struct VMChatGPTRegistration: Codable, Equatable {
    struct Session: Codable, Equatable {
        let generation: UUID
        let accessToken: String
        let refreshToken: String
        let scopes: Set<String>
        let expiresAt: Date
        let refreshAt: Date
    }

    let id: UUID
    let clientID: String
    let subject: String
    var email: String?
    var idToken: String?
    var session: Session?
    var needsConsent: Bool?

    var status: String {
        if needsConsent == true { return "ChatGPT plan access disabled" }
        return session == nil ? "signed out" : "signed in"
    }

    var label: String {
        let visible = email.map { String(decoding: $0.utf8.filter { (33...126).contains($0) }, as: UTF8.self) }
        return visible.flatMap { $0.isEmpty ? nil : String($0.prefix(120)) } ?? "ChatGPT account"
    }

    var relayApprovalIdentity: String { "\(label)\nRegistration ID \(id.uuidString)" }
}

struct VMChatGPTAccounts {
    private struct Settings: Codable {
        var hostID: String
        var active: UUID?
    }

    private static let settingsItem = "settings"
    private let keychain: VMChatGPTKeychain

    init() throws {
        try self.init(service: "local.agentctl.AgentVM.Manager.chatgpt")
    }

    init(service: String) throws {
        keychain = try VMChatGPTKeychain(service: service)
    }

    func registrations() throws -> [VMChatGPTRegistration] {
        try keychain.items().compactMap { item in
            guard let id = UUID(uuidString: item) else { return nil }
            return try load(id)
        }.sorted { $0.id.uuidString < $1.id.uuidString }
    }

    func activeID() throws -> UUID? { try settings()?.active }

    func hostID() throws -> String {
        let lock = try VMChatGPTLock("catalog")
        defer { withExtendedLifetime(lock) {} }
        return try loadOrCreateSettings().hostID
    }

    func load(_ id: UUID) throws -> VMChatGPTRegistration? {
        guard let account = try keychain.read(VMChatGPTRegistration.self, item: id.uuidString) else { return nil }
        guard account.id == id else { throw AgentVMError("The saved ChatGPT registration is invalid.") }
        return account
    }

    func select(_ id: UUID) throws {
        let lock = try VMChatGPTLock("catalog")
        defer { withExtendedLifetime(lock) {} }
        guard try load(id) != nil else { throw AgentVMError("No saved ChatGPT account has that ID.") }
        var settings = try loadOrCreateSettings()
        settings.active = id
        try keychain.write(settings, item: Self.settingsItem)
    }

    func publish(_ account: VMChatGPTRegistration, activate: Bool = true) throws {
        let lock = try VMChatGPTLock("catalog")
        defer { withExtendedLifetime(lock) {} }
        let saved = try registrations()
        guard !saved.contains(where: { $0.id != account.id && $0.clientID == account.clientID }) else {
            throw AgentVMError(
                "This ChatGPT registration is already saved. Select it from ‘agentctl vm chatgpt accounts’.")
        }
        var settings = try loadOrCreateSettings()
        try save(account)
        guard activate else { return }
        settings.active = account.id
        try keychain.write(settings, item: Self.settingsItem)
    }

    // Callers hold the registration's lifecycle lock and, for refresh, its refresh lock.
    func save(_ account: VMChatGPTRegistration) throws {
        try keychain.write(account, item: account.id.uuidString)
    }

    private func settings() throws -> Settings? { try keychain.read(Settings.self, item: Self.settingsItem) }

    private func loadOrCreateSettings() throws -> Settings {
        if let settings = try settings() { return settings }
        let settings = Settings(hostID: "urn:uuid:\(UUID().uuidString.lowercased())")
        try keychain.write(settings, item: Self.settingsItem)
        return settings
    }
}

private struct VMChatGPTKeychain {
    private let group: String
    private let service: String

    init(service: String) throws {
        guard let group = VMAdministratorKeychain.accessGroup else {
            throw AgentVMError("ChatGPT sign-in requires a Keychain-enabled AgentVM build on the Mac.")
        }
        self.group = group
        self.service = service
    }

    func read<Value: Decodable>(_ type: Value.Type, item: String) throws -> Value? {
        var selection = query(item: item)
        selection[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(selection as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try Self.check(status)
        guard let data = result as? Data, let value = try? JSONDecoder().decode(type, from: data) else {
            throw AgentVMError("The saved ChatGPT Keychain record is invalid.")
        }
        return value
    }

    func items() throws -> [String] {
        var selection = query(item: nil)
        selection[kSecReturnAttributes as String] = true
        selection[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: CFTypeRef?
        let status = SecItemCopyMatching(selection as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        try Self.check(status)
        guard let rows = result as? [[String: Any]] else {
            throw AgentVMError("The saved ChatGPT Keychain records are invalid.")
        }
        return rows.compactMap { $0[kSecAttrAccount as String] as? String }
    }

    func write(_ value: some Encodable, item: String) throws {
        let data = try JSONEncoder().encode(value)
        let selection = query(item: item)
        let attributes = [kSecValueData as String: data]
        let status = SecItemUpdate(selection as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var entry = selection
            entry[kSecValueData as String] = data
            entry[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            try Self.check(SecItemAdd(entry as CFDictionary, nil))
        } else {
            try Self.check(status)
        }
    }

    private func query(item: String?) -> [String: Any] {
        let context = LAContext()
        context.interactionNotAllowed = true
        var selection: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccessGroup as String: group,
            kSecAttrSynchronizable as String: false,
            kSecUseDataProtectionKeychain as String: true,
            kSecUseAuthenticationContext as String: context,
        ]
        selection[kSecAttrAccount as String] = item
        return selection
    }

    private static func check(_ status: OSStatus) throws {
        switch status {
        case errSecSuccess: return
        case errSecMissingEntitlement:
            throw AgentVMError("ChatGPT sign-in requires a Keychain-enabled AgentVM build on the Mac.")
        case errSecInteractionNotAllowed, errSecNotAvailable:
            throw AgentVMError("The ChatGPT Keychain is unavailable. Unlock the Mac and try again.")
        default: throw AgentVMError("The ChatGPT Keychain operation failed (\(status)).")
        }
    }
}

final class VMChatGPTLock {
    struct Busy: LocalizedError {
        var errorDescription: String? {
            "AgentVM is using this ChatGPT account. End any active Codex connections for this account and try again."
        }
    }

    private let descriptor: Int32

    init(_ name: String, shared: Bool = false) throws {
        let capacity = Int(PATH_MAX)
        var path = [CChar](repeating: 0, count: capacity)
        let count = confstr(_CS_DARWIN_USER_TEMP_DIR, &path, capacity)
        guard count > 0, count <= capacity,
            let directory = path.withUnsafeBufferPointer({ pointer in
                pointer.baseAddress.flatMap { String(validatingCString: $0) }
            })
        else { throw AgentVMError("Could not locate the Mac user’s temporary directory.") }
        let url = URL(filePath: directory).appending(path: "local.agentctl.AgentVM.Manager.chatgpt.\(name).lock")
        let fd = open(url.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw AgentVMError("Could not open the ChatGPT account lock.") }
        var keep = false
        defer { if !keep { close(fd) } }
        let mode = (shared ? LOCK_SH : LOCK_EX) | LOCK_NB
        while flock(fd, mode) != 0 {
            if errno == EINTR { continue }
            if errno == EWOULDBLOCK { throw Busy() }
            throw AgentVMError("Could not acquire the ChatGPT account lock.")
        }
        var held = stat()
        var current = stat()
        guard fstat(fd, &held) == 0, lstat(url.path, &current) == 0,
            held.st_mode & S_IFMT == S_IFREG, held.st_uid == geteuid(), held.st_mode & 0o077 == 0,
            held.st_nlink == 1, held.st_dev == current.st_dev, held.st_ino == current.st_ino
        else { throw AgentVMError("The ChatGPT account lock changed or has unsafe permissions.") }
        descriptor = fd
        keep = true
    }

    deinit { close(descriptor) }
}
