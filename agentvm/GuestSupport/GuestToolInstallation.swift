import Darwin
import Foundation

struct GuestToolObservations {
    private var session: GuestShutdown.Session?
    private var readings: [GuestDeveloperTool: GuestToolInstallation] = [:]
    private var pending: [GuestDeveloperTool: UUID] = [:]

    func status(for tool: GuestDeveloperTool, session: GuestShutdown.Session?) -> GuestToolInstallation? {
        self.session == session ? readings[tool] : nil
    }

    mutating func updateSession(_ session: GuestShutdown.Session?) {
        guard self.session != session else { return }
        self.session = session
        readings.removeAll()
        pending.removeAll()
    }

    mutating func begin(_ tool: GuestDeveloperTool, session: GuestShutdown.Session?) -> UUID? {
        guard self.session == session else { return nil }
        let request = UUID()
        pending[tool] = request
        return request
    }

    mutating func finish(_ tool: GuestDeveloperTool, request: UUID, status: GuestToolInstallation) {
        guard pending[tool] == request else { return }
        pending[tool] = nil
        readings[tool] = status
    }
}

enum GuestToolInstallation: Equatable, Sendable {
    case notDetected, unavailable
    case installed(version: String, build: String?, supported: Bool)

    static let cltDirectory = "/Library/Developer/CommandLineTools"
    static let cltCompiler = "\(cltDirectory)/usr/bin/clang"
    static let cltSDK = "\(cltDirectory)/SDKs/MacOSX.sdk"

    static var codexExecutable: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: ".local/bin/codex")
    }

    var isInstalled: Bool {
        if case .installed = self { return true }
        return false
    }

    var summary: String {
        switch self {
        case .notDetected: return "Not detected"
        case .unavailable: return "Couldn’t verify installation"
        case .installed(let version, let build, let supported):
            let release = build.map { "\(version) (\($0))" } ?? version
            return supported ? release : "\(release) requires a newer macOS"
        }
    }

    static func detect(_ tool: GuestDeveloperTool, requireRuntime: Bool = false) async -> Self {
        await Task.detached(priority: .utility) {
            switch tool {
            case .xcode:
                let home = FileManager.default.homeDirectoryForCurrentUser
                let directories = [
                    URL(filePath: "/Applications", directoryHint: .isDirectory),
                    home.appending(path: "Applications", directoryHint: .isDirectory),
                ]
                return findXcode(in: directories, macOS: ProcessInfo.processInfo.operatingSystemVersion)
            case .commandLineTools:
                guard isRegularExecutable(cltCompiler) else { return .notDetected }
                guard let receipt = readReceipt("com.apple.pkg.CLTools_Executables"),
                    let version = cltVersion(from: receipt)
                else {
                    return .unavailable
                }
                return .installed(version: version, build: nil, supported: true)
            case .homebrew:
                guard isRegularExecutable(GuestHomebrewPackage.executable) else { return .notDetected }
                let brew = GuestHomebrewPackage.executable
                let options = ["HOMEBREW_NO_AUTO_UPDATE=1", brew, "--version"]
                let arguments = GuestHomebrewPackage.toolchainEnvironment + options
                let output = readToolOutput("/usr/bin/env", arguments)
                return homebrewStatus(
                    output: output, receipt: readReceipt(GuestHomebrewPackage.receipt), requireRuntime: requireRuntime)
            case .codex:
                let path = codexExecutable.path
                guard isRegularExecutable(path) else { return .notDetected }
                guard let output = readToolOutput(path, ["--version"]),
                    let version = reportedVersion(String(decoding: output, as: UTF8.self), prefix: "codex-cli ")
                else { return .unavailable }
                return .installed(version: version, build: nil, supported: true)
            }
        }.value
    }

    static func homebrewStatus(output: Data?, receipt: @autoclosure () -> Data?, requireRuntime: Bool) -> Self {
        if let output, let version = reportedVersion(String(decoding: output, as: UTF8.self), prefix: "Homebrew ") {
            return .installed(version: version, build: nil, supported: true)
        }
        guard !requireRuntime, let receipt = receipt(),
            let version = packageVersion(from: receipt, receipt: GuestHomebrewPackage.receipt)
        else { return .unavailable }
        return .installed(version: version, build: nil, supported: true)
    }

    static func findXcode(in directories: [URL], macOS: OperatingSystemVersion) -> Self {
        var foundUnreadable = false
        for directory in directories {
            let applications: [URL]
            do {
                applications = try FileManager.default.contentsOfDirectory(
                    at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            } catch CocoaError.fileReadNoSuchFile {
                continue
            } catch {
                foundUnreadable = true
                continue
            }
            let namedXcodes = applications.filter {
                $0.pathExtension == "app" && $0.lastPathComponent.hasPrefix("Xcode")
            }
            let canonical = directory.appending(path: "Xcode.app", directoryHint: .isDirectory)
            let candidates = namedXcodes.sorted {
                let lhs = ($0.path == canonical.path ? 0 : 1, $0.lastPathComponent)
                let rhs = ($1.path == canonical.path ? 0 : 1, $1.lastPathComponent)
                return lhs < rhs
            }
            for app in candidates {
                if let installation = xcodeInstallation(at: app, macOS: macOS) { return installation }
                foundUnreadable = true
            }
        }
        return foundUnreadable ? .unavailable : .notDetected
    }

    static func cltVersion(from data: Data) -> String? {
        packageVersion(from: data, receipt: "com.apple.pkg.CLTools_Executables")
    }

    static func packageVersion(from data: Data, receipt: String) -> String? {
        guard let info = plist(data), info["pkgid"] as? String == receipt else { return nil }
        return versionText(info["pkg-version"])
    }

    static func reportedVersion(_ output: String, prefix: String) -> String? {
        guard let line = output.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix(prefix) }) else {
            return nil
        }
        let version = String(line.dropFirst(prefix.count))
        guard version.first?.isASCII == true, version.first?.isNumber == true, GuestDetails.isVersionText(version)
        else { return nil }
        return version
    }

    static func xcodeInstallation(at app: URL, macOS: OperatingSystemVersion) -> Self? {
        let contents = app.appending(path: "Contents", directoryHint: .isDirectory)
        guard let info = boundedPlist(at: contents.appending(path: "Info.plist")),
            info["CFBundleIdentifier"] as? String == "com.apple.dt.Xcode",
            isRegularExecutable(contents.appending(path: "MacOS/Xcode").path),
            let version = versionText(info["CFBundleShortVersionString"])
        else { return nil }
        let versionPlist = boundedPlist(at: contents.appending(path: "version.plist"))
        let build = versionText(versionPlist?["ProductBuildVersion"])
        let required = (info["LSMinimumSystemVersion"] as? String).flatMap(GuestMacOSVersion.init)
        let supported = required.map { GuestMacOSVersion(macOS) >= $0 } ?? true
        return .installed(version: version, build: build, supported: supported)
    }

    private static func isRegularExecutable(_ path: String) -> Bool {
        var info = stat()
        return stat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_size > 0
            && FileManager.default.isExecutableFile(atPath: path)
    }

    private static func versionText(_ value: Any?) -> String? {
        guard let text = value as? String, GuestDetails.isVersionText(text) else { return nil }
        return text
    }

    private static func plist(_ data: Data) -> [String: Any]? {
        (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }

    static func boundedPlist(at url: URL) -> [String: Any]? {
        let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        let limit = 128 * 1024
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
            (1...Int64(limit)).contains(info.st_size),
            let data = try? handle.read(upToCount: limit + 1), data.count <= limit
        else { return nil }
        return plist(data)
    }

    private static func readReceipt(_ id: String) -> Data? {
        readToolOutput("/usr/sbin/pkgutil", ["--pkg-info-plist", id])
    }

    private static func readToolOutput(_ executable: String, _ arguments: [String]) -> Data? {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(filePath: executable)
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        try? output.fileHandleForWriting.close()
        defer { if process.isRunning { process.terminate() } }
        let deadline = ContinuousClock.now + .seconds(2)
        let descriptor = output.fileHandleForReading.fileDescriptor
        var chunk = [UInt8](repeating: 0, count: 1024)
        var data = Data()
        while GuestSocketIO.ready(descriptor, for: POLLIN | POLLHUP, deadline: deadline) {
            let count = read(descriptor, &chunk, chunk.count)
            if count == 0 { break }
            if count < 0, errno == EINTR { continue }
            guard count > 0, data.count + count <= 16_384 else { return nil }
            data.append(contentsOf: chunk.prefix(count))
        }
        while process.isRunning, ContinuousClock.now < deadline { Thread.sleep(forTimeInterval: 0.01) }
        return !process.isRunning && process.terminationStatus == 0 ? data : nil
    }
}

struct GuestMacOSVersion: Comparable, Sendable {
    let major: Int
    let minor: Int
    let patch: Int

    init(_ version: OperatingSystemVersion) {
        major = version.majorVersion
        minor = version.minorVersion
        patch = version.patchVersion
    }

    init?(_ text: String) {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        let values = parts.compactMap { Int($0) }
        guard (1...3).contains(parts.count), values.count == parts.count,
            parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } })
        else { return nil }
        major = values[0]
        minor = values.count > 1 ? values[1] : 0
        patch = values.count > 2 ? values[2] : 0
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }
}
