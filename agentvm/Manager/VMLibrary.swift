import Darwin
import Foundation

struct VMCreationAttempt: Codable, Equatable, Identifiable, Sendable {
    enum Status: String, Codable, Sendable {
        case restoring, failed, cancelled
    }

    let id: UUID
    var options: VMCreation
    var status: Status
    var message: String?
}

struct VMLibrary: Sendable {
    struct Selection: Equatable, Sendable {
        enum Kind: Equatable, Sendable {
            case existing, empty, installersOnly
        }

        let root: URL
        let kind: Kind
        fileprivate let device: dev_t
        fileprivate let inode: ino_t
    }

    let root: URL
    private let mustExist: Bool

    init(root: URL, mustExist: Bool = false) {
        self.root = root
        self.mustExist = mustExist
    }

    private static var preferences: UserDefaults {
        let managerBundleID = "local.agentctl.AgentVM.Manager"
        if Bundle.main.bundleIdentifier == managerBundleID { return .standard }
        return UserDefaults(suiteName: managerBundleID) ?? .standard
    }
    private static let locationKey = "LibraryLocation"

    static func hasEnvironmentOverride(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        environment["AGENTVM_STATE_DIR"].map { !$0.isEmpty } == true
    }

    static func configured(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        preferences: UserDefaults = Self.preferences
    ) -> Self {
        if let path = environment["AGENTVM_STATE_DIR"], !path.isEmpty {
            return Self(root: URL(filePath: path, directoryHint: .isDirectory).standardizedFileURL)
        }
        if let path = preferences.string(forKey: locationKey), path.hasPrefix("/") {
            return Self(root: URL(filePath: path, directoryHint: .isDirectory).standardizedFileURL, mustExist: true)
        }
        return Self(
            root: FileManager.default.homeDirectoryForCurrentUser
                .appending(path: "Library/Application Support/AgentVM", directoryHint: .isDirectory))
    }

    static func choose(_ url: URL, preferences: UserDefaults = Self.preferences) throws -> Self {
        try choose(inspectSelection(url), preferences: preferences)
    }

    static func inspectSelection(_ url: URL) throws -> Selection {
        guard url.isFileURL else { throw AgentVMError("Choose an AgentVM library folder in Finder.") }
        let library = Self(root: url.standardizedFileURL, mustExist: true)
        let identity = try library.ownedDirectoryStatus(at: library.root)
        let catalog = [library.instances, library.attemptsDirectory, library.basesDirectory]
        let contents = try FileManager.default.contentsOfDirectory(atPath: library.root.path)
            .filter { $0 != ".DS_Store" }
        let cacheOnly = try contents == ["installers"] && VMRestoreImageCache.recognizesCatalog(in: library)
        let kind: Selection.Kind
        if contents.isEmpty {
            kind = .empty
        } else if cacheOnly {
            kind = .installersOnly
        } else {
            guard Set(catalog.map(\.lastPathComponent)).isSubset(of: Set(contents)) else {
                throw AgentVMError("Choose an existing AgentVM library or an empty folder.")
            }
            for directory in catalog { try library.requireOwnedDirectory(directory) }
            _ = try library.records()
            _ = try library.attempts()
            _ = try VMBaseStore(library: library).revisions()
            kind = .existing
        }
        return Selection(root: library.root, kind: kind, device: identity.st_dev, inode: identity.st_ino)
    }

    static func choose(_ selection: Selection, preferences: UserDefaults = Self.preferences) throws -> Self {
        guard (try? inspectSelection(selection.root)) == selection else {
            throw AgentVMError("The selected folder changed. Choose the library again.")
        }
        let library = Self(root: selection.root, mustExist: true)
        if selection.kind != .existing { try library.initializeCatalog(for: selection) }
        let identity = try library.ownedDirectoryStatus(at: selection.root)
        guard identity.st_dev == selection.device, identity.st_ino == selection.inode else {
            throw AgentVMError("The selected folder changed. Choose the library again.")
        }
        preferences.set(selection.root.path, forKey: locationKey)
        return library
    }

    private func initializeCatalog(for selection: Selection) throws {
        let directory = open(selection.root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw AgentVMError("The selected folder changed. Choose the library again.") }
        defer { close(directory) }
        var identity = stat()
        guard fstat(directory, &identity) == 0, Self.isOwnedDirectory(identity),
            identity.st_dev == selection.device, identity.st_ino == selection.inode
        else { throw AgentVMError("The selected folder changed. Choose the library again.") }

        for path in [instances, attemptsDirectory, basesDirectory] {
            let name = path.lastPathComponent
            if mkdirat(directory, name, 0o700) != 0, errno != EEXIST {
                throw AgentVMError("Could not create “\(name)”: \(String(cString: strerror(errno)))")
            }
            var child = stat()
            guard fstatat(directory, name, &child, AT_SYMLINK_NOFOLLOW) == 0, Self.isOwnedDirectory(child) else {
                throw AgentVMError("Could not verify the selected library’s “\(name)” folder.")
            }
        }
    }

    var libraryPickerDirectory: URL {
        var folder = root
        while folder.path != "/" {
            var isDirectory = ObjCBool(false)
            if FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue {
                return folder
            }
            folder = folder.deletingLastPathComponent()
        }
        return folder
    }

    func prepareForFinder() throws {
        if !mustExist, !FileManager.default.fileExists(atPath: root.path) { try prepare() }
        try requireOwnedDirectory(root)
    }

    func prepare() throws {
        try prepareRoot()
        for directory in [instances, attemptsDirectory, basesDirectory] {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            try requireOwnedDirectory(directory)
        }
    }

    func prepareRoot() throws {
        if !mustExist {
            try FileManager.default.createDirectory(
                at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        try requireOwnedDirectory(root)
    }

    func records() throws -> [VMRecord] {
        try entries(in: instances).compactMap { directory in
            let record: VMRecord
            do {
                record = try read(VMRecord.self, from: directory.appending(path: "vm.json"))
            } catch CocoaError.fileReadNoSuchFile {
                var info = stat()
                if lstat(directory.path, &info) == -1, errno == ENOENT { return nil }
                throw AgentVMError("The VM record is missing from its directory: \(directory.path)")
            }
            guard UUID(uuidString: directory.lastPathComponent) == record.id else {
                throw AgentVMError("The VM record does not match its directory: \(directory.path)")
            }
            return record
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func attempts() throws -> [VMCreationAttempt] {
        try entries(in: attemptsDirectory).compactMap { directory in
            let location = directory.appending(path: "attempt.json")
            guard var attempt = try readIfPresent(VMCreationAttempt.self, from: location) else { return nil }
            guard UUID(uuidString: directory.lastPathComponent) == attempt.id else {
                throw AgentVMError("The restore record does not match its directory: \(directory.path)")
            }
            if FileManager.default.fileExists(atPath: instance(attempt.id).path) { return nil }
            if attempt.status == .restoring, !VMFileLock.isHeld(at: attemptLock(attempt.id)) {
                attempt.status = .failed
                attempt.message = "Restore was interrupted. Retry to start a fresh restore."
            }
            return attempt
        }
    }

    func begin(_ options: VMCreation) throws -> VMCreationAttempt {
        try checkNameAvailability(options.name)
        try prepare()
        let attempt = VMCreationAttempt(id: UUID(), options: options, status: .restoring)
        try FileManager.default.createDirectory(
            at: attemptDirectory(attempt.id), withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        try save(attempt)
        return attempt
    }

    func save(_ attempt: VMCreationAttempt) throws {
        try write(attempt, to: attemptDirectory(attempt.id).appending(path: "attempt.json"))
    }

    func checkNameAvailability(_ enteredName: String, excluding id: UUID? = nil) throws {
        let name = enteredName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let key = canonicalName(name)
        guard try !records().contains(where: { $0.id != id && canonicalName($0.name) == key }) else {
            throw AgentVMError("A VM already uses the name “\(name)”.")
        }
    }

    func discard(_ id: UUID) throws {
        let directory = attemptDirectory(id)
        let lock = try lockAttempt(id)
        defer { lock.release() }
        let retired = attemptsDirectory.appending(path: ".discarded-\(id.uuidString)")
        guard renamex_np(directory.path, retired.path, UInt32(RENAME_EXCL)) == 0 else {
            throw AgentVMError("Could not discard this restore attempt: \(String(cString: strerror(errno)))")
        }
        try FileManager.default.removeItem(at: retired)
    }

    func publish(
        _ record: VMRecord, from stage: URL, credentialSource: VMAdministratorKeychain.Subject? = nil,
        warn: VMAdministratorKeychain.Warning = VMAdministratorKeychain.reportWarning
    ) throws -> VMRecord {
        let lock = try VMFileLock(at: root.appending(path: "publish.lock"), wait: true)
        defer { lock.release() }
        let existing = try records()
        let names = Set(existing.map { canonicalName($0.name) })
        let name: String
        if record.name.isEmpty {
            name =
                (1...).lazy.map { String(format: "agent-vm-%02lld", Int64($0)) }
                .first { !names.contains($0) } ?? "agent-vm-\(record.id.uuidString)"
        } else {
            name = record.name
        }
        guard !names.contains(canonicalName(name)) else {
            throw AgentVMError("A VM already uses the name “\(name)”.")
        }
        if let shares = record.sharedFolders {
            _ = try VMSharedFolder.validated(shares, supported: record.supportsSharedFolders, library: self)
        }
        var published = record
        published.name = name
        if let plan = published.setupPlan {
            if let ids = plan.softwareJobs {
                let file = stage.appending(path: VMInstallationQueueStore.filename)
                let queue = try read(GuestInstallationQueue.self, from: file)
                guard queue.vm == published.id, !ids.isEmpty, ids == queue.setupJobs,
                    ids == Set(queue.waiting.map(\.id))
                else {
                    throw AgentVMError("The initial installation queue changed. Review the software selections.")
                }
                let catalog = VMInstallerLibrary(library: self)
                for job in queue.jobs {
                    if let item = job.media { try catalog.checkSelection(item.id) }
                }
            }
            var progress = VMSetupProgress(plan: plan, supportsGuest: published.supportsAgentVMGuest)
            if published.supportsAgentVMGuest { progress.restart = VMSetupRestart() }
            progress.recordRestore(at: .now)
            try write(progress, to: stage.appending(path: VMSetupProgress.filename))
        }
        try write(published, to: stage.appending(path: "vm.json"))
        guard renamex_np(stage.path, instance(record.id).path, UInt32(RENAME_EXCL)) == 0 else {
            throw AgentVMError("Could not publish the VM: \(String(cString: strerror(errno)))")
        }
        if let credentialSource, published.temporaryTest != true {
            VMAdministratorKeychain.Subject(vm: published).inherit(from: credentialSource, in: self, warn: warn)
        }
        return published
    }

    func canonicalName(_ name: String) -> String {
        name.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
    }

    func instance(_ id: UUID) -> URL { instances.appending(path: id.uuidString, directoryHint: .isDirectory) }

    func attemptDirectory(_ id: UUID) -> URL {
        attemptsDirectory.appending(path: id.uuidString, directoryHint: .isDirectory)
    }

    func attemptLock(_ id: UUID) -> URL { attemptDirectory(id).appending(path: "restore.lock") }

    func lockAttempt(_ id: UUID) throws -> VMFileLock {
        try requireOwnedDirectory(attemptsDirectory)
        try requireOwnedDirectory(attemptDirectory(id))
        let lock = try VMFileLock(at: attemptLock(id))
        let saved = try read(VMCreationAttempt.self, from: attemptDirectory(id).appending(path: "attempt.json"))
        guard saved.id == id, !FileManager.default.fileExists(atPath: instance(id).path) else {
            throw AgentVMError("This restore attempt is no longer available.")
        }
        return lock
    }

    private var instances: URL { root.appending(path: "vms", directoryHint: .isDirectory) }
    private var attemptsDirectory: URL { root.appending(path: "restore-attempts", directoryHint: .isDirectory) }
    var basesDirectory: URL { root.appending(path: "bases", directoryHint: .isDirectory) }

    func entries(in directory: URL) throws -> [URL] {
        try requireAvailableLocation()
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        try requireOwnedDirectory(directory)
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
            .filter { location in
                guard UUID(uuidString: location.lastPathComponent) != nil else { return false }
                do {
                    let info = try location.resourceValues(forKeys: keys)
                    return info.isDirectory == true && info.isSymbolicLink == false
                } catch CocoaError.fileReadNoSuchFile {
                    return false
                }
            }
    }

    func requireAvailableLocation() throws {
        if mustExist { try requireOwnedDirectory(root) }
    }

    func requireOwnedDirectory(_ url: URL) throws {
        _ = try ownedDirectoryStatus(at: url)
    }

    private func ownedDirectoryStatus(at url: URL) throws -> stat {
        var info = stat()
        guard lstat(url.path, &info) == 0, Self.isOwnedDirectory(info) else {
            throw AgentVMError("Choose a library directory you own that other users cannot modify: \(url.path)")
        }
        return info
    }

    private static func isOwnedDirectory(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFDIR && info.st_uid == geteuid() && info.st_mode & 0o022 == 0
    }

    func write(_ value: some Encodable, to location: URL) throws {
        try JSONEncoder().encode(value).write(to: location, options: .atomic)
    }

    func read<Value: Decodable>(_ type: Value.Type, from location: URL) throws -> Value {
        try JSONDecoder().decode(type, from: Data(contentsOf: location))
    }

    private func readIfPresent<Value: Decodable>(_ type: Value.Type, from location: URL) throws -> Value? {
        do {
            return try read(type, from: location)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }
}

final class VMFileLock {
    private var descriptor: Int32
    private enum Contention: Error { case busy }

    static func tryAcquire(at file: URL) throws -> VMFileLock? {
        do {
            return try VMFileLock(at: file, distinguishContention: true)
        } catch Contention.busy {
            return nil
        }
    }

    init(at file: URL, wait: Bool = false, distinguishContention: Bool = false) throws {
        let fd = open(file.path, O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_RDWR, 0o600)
        guard fd >= 0 else { throw AgentVMError("Could not open the VM lock: \(String(cString: strerror(errno)))") }
        guard flock(fd, wait ? LOCK_EX : LOCK_EX | LOCK_NB) == 0 else {
            let blocked = errno == EWOULDBLOCK
            let reason = String(cString: strerror(errno))
            close(fd)
            if distinguishContention, blocked { throw Contention.busy }
            throw AgentVMError("Another operation owns the VM lock: \(reason)")
        }
        var held = stat()
        var current = stat()
        guard fstat(fd, &held) == 0, lstat(file.path, &current) == 0,
            held.st_mode & S_IFMT == S_IFREG, held.st_uid == geteuid(),
            held.st_dev == current.st_dev, held.st_ino == current.st_ino
        else {
            close(fd)
            throw AgentVMError("The VM lock changed while opening it.")
        }
        descriptor = fd
    }

    deinit { release() }

    func release() {
        guard descriptor >= 0 else { return }
        close(descriptor)
        descriptor = -1
    }

    func holds(_ file: URL) -> Bool {
        var held = stat()
        var current = stat()
        return descriptor >= 0 && fstat(descriptor, &held) == 0 && lstat(file.path, &current) == 0
            && held.st_dev == current.st_dev && held.st_ino == current.st_ino
    }

    func childLease() throws -> FileHandle {
        let child = fcntl(descriptor, F_DUPFD_CLOEXEC, 3)
        guard child >= 0 else { throw AgentVMError("Could not pass the restore lease to the installer.") }
        return FileHandle(fileDescriptor: child, closeOnDealloc: true)
    }

    static func inheritedLease(matches file: URL) -> Bool {
        var inherited = stat()
        var expected = stat()
        return fstat(STDIN_FILENO, &inherited) == 0 && lstat(file.path, &expected) == 0
            && inherited.st_mode & S_IFMT == S_IFREG && inherited.st_uid == geteuid()
            && inherited.st_dev == expected.st_dev && inherited.st_ino == expected.st_ino
            && isHeld(at: file)
            && flock(STDIN_FILENO, LOCK_EX | LOCK_NB) == 0
    }

    static func isHeld(at file: URL) -> Bool {
        let fd = open(file.path, O_CLOEXEC | O_NOFOLLOW | O_RDONLY)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return flock(fd, LOCK_EX | LOCK_NB) == -1 && errno == EWOULDBLOCK
    }
}
