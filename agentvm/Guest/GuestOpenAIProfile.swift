import Darwin
import Foundation

nonisolated struct GuestOpenAIProfile {
    let home: URL
    let codex: URL
    let directory: URL
    let serviceDirectory: URL
    let socket: URL

    private static let signature = "# Managed by AgentVM. This profile is refreshed when the ChatGPT route starts."

    init() throws {
        let files = FileManager.default
        home = files.homeDirectoryForCurrentUser
        codex = home.appending(path: ".local/bin/codex")
        directory = home.appending(path: ".codex", directoryHint: .isDirectory)
        serviceDirectory = home.appending(path: GuestOpenAIRoute.serviceDirectory, directoryHint: .isDirectory)
        socket = home.appending(path: GuestOpenAIRoute.sharedSocket)
        guard files.isExecutableFile(atPath: codex.path) else {
            throw GuestDeveloperToolsError("Install the full Codex package in the guest before opening a connection.")
        }
        try files.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Self.requireOwnedDirectory(directory, privateDirectory: false)
        try files.createDirectory(
            at: serviceDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Self.requireOwnedDirectory(serviceDirectory, privateDirectory: true)
    }

    private static func requireOwnedDirectory(_ path: URL, privateDirectory: Bool) throws {
        var info = stat()
        let prohibited: mode_t = privateDirectory ? 0o077 : 0o022
        guard lstat(path.path, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFDIR,
            info.st_mode & prohibited == 0
        else { throw GuestDeveloperToolsError("The Codex connection needs a directory owned by this guest user.") }
    }

    var environment: [String: String] {
        var environment = ProcessInfo.processInfo.environment
        for key in ["OPENAI_API_KEY", "CODEX_API_KEY", "CODEX_ACCESS_TOKEN", "AGENTVM_CODEX_CAPABILITY"] {
            environment.removeValue(forKey: key)
        }
        environment["CODEX_HOME"] = directory.path
        environment["CODEX_INTERNAL_APP_SERVER_REMOTE_CONTROL_DISABLED"] = "1"
        let path = environment["PATH"] ?? "/usr/bin:/bin"
        environment["PATH"] = home.appending(path: ".local/bin").path + ":/opt/homebrew/bin:/usr/local/bin:" + path
        for key in ["NO_PROXY", "no_proxy"] {
            let exclusions = environment[key]?.split(separator: ",").map(String.init) ?? []
            environment[key] = (exclusions + ["127.0.0.1", "localhost", "::1"]).joined(separator: ",")
        }
        return environment
    }

    func server(settings: [String] = [], transport: String? = nil, cwd: URL? = nil) -> Process {
        let process = Process()
        process.executableURL = codex
        process.arguments =
            ["app-server", "--listen", transport ?? "unix://\(socket.path)"]
            + settings.flatMap { ["-c", $0] }
        process.currentDirectoryURL = cwd ?? home
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return process
    }

    func configure(
        baseURL: String, catalog: Data, model: String, registration: UUID, authArguments: [String],
        foregroundDirectory: URL? = nil
    ) throws -> [String] {
        guard let guest = Bundle.main.executableURL else {
            throw GuestDeveloperToolsError("Could not locate the guest authorization helper.")
        }
        let catalogURL = (foregroundDirectory ?? serviceDirectory)
            .appending(path: "agentvm-models-\(UUID().uuidString).json")
        try catalog.write(to: catalogURL, options: .withoutOverwriting)
        var published = false
        defer { if !published { try? FileManager.default.removeItem(at: catalogURL) } }
        let provider = GuestOpenAIRoute.provider(for: registration)
        let table = try [
            "name=\(Self.quoted("ChatGPT on the Mac"))",
            "base_url=\(Self.quoted(baseURL))",
            "wire_api=\"responses\"", "supports_websockets=false", "request_max_retries=0", "stream_max_retries=0",
            "auth={command=\(Self.quoted(guest.path)),args=[\(authArguments.map(Self.quoted).joined(separator: ","))]}",
        ].joined(separator: ",")
        let settings = try [
            "model=\(Self.quoted(model))",
            "model_provider=\(Self.quoted(provider))",
            "model_catalog_json=\(Self.quoted(catalogURL.path))",
            "web_search=\"disabled\"",
            "check_for_update_on_startup=false",
            "cli_auth_credentials_store=\"ephemeral\"",
            "features.daemon_auto_start=false",
            "features.unbounded_connection_retries=false",
            "model_providers.\(provider)={\(table)}",
        ]
        if foregroundDirectory == nil {
            let overlay = directory.appending(path: GuestOpenAIRoute.profileFile)
            let existing = try Self.isOwnedProfile(overlay)
            let contents = ([Self.signature] + settings).joined(separator: "\n") + "\n"
            try Data(contents.utf8).write(to: overlay, options: existing ? .atomic : .withoutOverwriting)
            discardOldCatalogs(keeping: catalogURL)
        }
        published = true
        return settings
    }

    static let foregroundManifestName = "foreground.json"

    static func foregroundSettings(at path: String) throws -> [String] {
        let file = URL(filePath: path)
        let folder = file.deletingLastPathComponent()
        let unavailable = GuestDeveloperToolsError("The foreground Codex connection is unavailable.")
        guard file.lastPathComponent == foregroundManifestName,
            folder.deletingLastPathComponent().path == "/private/tmp",
            folder.lastPathComponent.hasPrefix("agentvm-chatgpt.")
        else { throw unavailable }
        try requireOwnedDirectory(folder, privateDirectory: true)
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw unavailable }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG,
            (1...64 * 1024).contains(info.st_size),
            let data = try input.read(upToCount: Int(info.st_size)),
            let settings = try? JSONDecoder().decode([String].self, from: data), !settings.isEmpty
        else { throw unavailable }
        return settings
    }

    private static func quoted(_ value: String) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    private static func isOwnedProfile(_ path: URL) throws -> Bool {
        var info = stat()
        if lstat(path.path, &info) != 0, errno == ENOENT { return false }
        guard info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG, info.st_size <= 64 * 1024,
            let text = try? String(contentsOf: path, encoding: .utf8),
            text.hasPrefix(signature + "\n")
        else {
            throw GuestDeveloperToolsError(
                "The agentvm-chatgpt profile already exists. Rename that profile before starting the connection.")
        }
        return true
    }

    private func discardOldCatalogs(keeping current: URL) {
        let files = FileManager.default
        guard let entries = try? files.contentsOfDirectory(at: serviceDirectory, includingPropertiesForKeys: nil)
        else { return }
        for entry in entries where entry != current && entry.pathExtension == "json" {
            let stem = entry.deletingPathExtension().lastPathComponent
            let prefix = "agentvm-models-"
            var file = stat()
            guard stem.hasPrefix(prefix), UUID(uuidString: String(stem.dropFirst(prefix.count))) != nil,
                lstat(entry.path, &file) == 0, file.st_uid == geteuid(), file.st_mode & S_IFMT == S_IFREG
            else { continue }
            try? files.removeItem(at: entry)
        }
    }
}
