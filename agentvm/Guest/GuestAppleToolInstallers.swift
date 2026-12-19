import Darwin
import Foundation

struct GuestAppleToolInstallers {
    let commands: GuestDeveloperToolsCommand

    private static let receipt = "com.apple.pkg.CLTools_Executables"
    private static let executables = "CLTools_Executables.pkg"

    func installCLT(_ archive: URL, format: String) throws -> GuestDeveloperToolsReport.Result {
        guard format == "dmg" else { return try .init(tool: .commandLineTools, version: installCLTPackage(archive)) }
        let mount = URL(filePath: "/private/var/tmp", directoryHint: .isDirectory)
            .appending(path: "agentvm-clt-mount-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: mount, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { _ = rmdir(mount.path) }
        do {
            _ = try commands.run(
                "/usr/bin/hdiutil", ["attach", "-readonly", "-nobrowse", "-mountpoint", mount.path, archive.path],
                timeout: nil)
            let packages = try FileManager.default.contentsOfDirectory(at: mount, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "pkg" }
            guard packages.count == 1, let package = packages.first else {
                throw GuestDeveloperToolsError("Choose Apple’s standalone Command Line Tools installer.")
            }
            let version = try installCLTPackage(package)
            _ = try commands.run("/usr/bin/hdiutil", ["detach", mount.path])
            return .init(tool: .commandLineTools, version: version)
        } catch {
            _ = try? commands.run("/usr/bin/hdiutil", ["detach", mount.path])
            throw error
        }
    }

    private func installCLTPackage(_ package: URL) throws -> String {
        let (file, _) = try GuestDeveloperToolsJob.openFile(package)
        try file.close()
        let signature = try commands.run("/usr/sbin/pkgutil", ["--check-signature", package.path]).output
        guard GuestApplePackageTrust.isSoftwareUpdateSignature(signature) else {
            let status = signature.split(whereSeparator: \.isNewline).first { $0.contains("Status:") }
            let detail = status.map { $0.trimmingCharacters(in: .whitespaces) } ?? "No trust status."
            throw GuestDeveloperToolsError("Could not verify Apple’s Software Update signature. \(detail)")
        }
        let expectedVersion = try verifyCLTMetadata(package)
        _ = try commands.run("/usr/sbin/installer", ["-pkg", package.path, "-target", "/"], timeout: nil)
        let receipt = try commands.run("/usr/sbin/pkgutil", ["--pkg-info-plist", Self.receipt]).output
        let version = GuestToolInstallation.cltVersion(from: Data(receipt.utf8))
        guard version == expectedVersion else {
            throw GuestDeveloperToolsError("The installed compiler receipt does not match the selected package.")
        }
        return expectedVersion
    }

    private func verifyCLTMetadata(_ package: URL) throws -> String {
        let metadata = commands.work.appending(path: "CLTMetadata", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: false)
        _ = try commands.run("/usr/bin/xar", ["-x", "-f", package.path, "-C", metadata.path, "^Distribution$"])
        let distribution = try readXML(metadata.appending(path: "Distribution"))
        let references = try distribution.nodes(
            forXPath: "/installer-gui-script//pkg-ref[normalize-space(text()) != '']")
        guard (1...32).contains(references.count) else { throw invalidCLT }
        var components: [String: String] = [:]
        for node in references {
            guard let element = node as? XMLElement,
                let id = element.attribute(forName: "id")?.stringValue, id.hasPrefix("com.apple.pkg.CLTools_"),
                let text = element.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                text.range(of: #"\A#CLTools_[A-Za-z0-9_]+\.pkg\z"#, options: .regularExpression) != nil,
                components.updateValue(id, forKey: String(text.dropFirst())) == nil
            else { throw invalidCLT }
        }
        guard components[Self.executables] == Self.receipt else { throw invalidCLT }
        let patterns = components.keys.sorted().map { "^\(NSRegularExpression.escapedPattern(for: $0))/PackageInfo$" }
        _ = try commands.run("/usr/bin/xar", ["-x", "-f", package.path, "-C", metadata.path] + patterns)
        var executableVersion: String?
        for (component, id) in components {
            let xml = try readXML(metadata.appending(path: component).appending(path: "PackageInfo"))
            guard let info = xml.rootElement(), info.name == "pkg-info",
                info.attribute(forName: "identifier")?.stringValue == id
            else { throw invalidCLT }
            if component == Self.executables { executableVersion = info.attribute(forName: "version")?.stringValue }
        }
        guard let executableVersion, GuestDetails.isVersionText(executableVersion) else { throw invalidCLT }
        return executableVersion
    }

    private var invalidCLT: GuestDeveloperToolsError {
        GuestDeveloperToolsError("The package is not a complete standalone Command Line Tools installer.")
    }

    private func readXML(_ url: URL) throws -> XMLDocument {
        let (file, size) = try GuestDeveloperToolsJob.openFile(url)
        defer { try? file.close() }
        let limit = 131_072
        guard size <= Int64(limit), let data = try file.read(upToCount: limit + 1), data.count <= limit else {
            throw invalidCLT
        }
        return try XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever])
    }

    func prepareXcode(_ archive: URL, format: String) throws -> (path: URL, codeHash: String) {
        guard geteuid() != 0 else { throw GuestDeveloperToolsError("Xcode extraction must use the guest account.") }
        let expansion = commands.work.appending(path: "XcodeExpansion", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: expansion, withIntermediateDirectories: false)
        let extractor = GuestDeveloperToolsCommand(work: expansion)
        if format == "xip" {
            _ = try extractor.run("/usr/bin/xip", ["--expand", archive.path], timeout: .seconds(1800))
        } else {
            let archiveutil = "/usr/bin/archiveutil"
            guard FileManager.default.isExecutableFile(atPath: archiveutil) else {
                throw GuestDeveloperToolsError("This macOS version cannot extract Xcode AEA archives.")
            }
            _ = try extractor.run(archiveutil, ["extractXcodeAEA", archive.path], timeout: .seconds(1800))
        }
        let applications = try FileManager.default.contentsOfDirectory(at: expansion, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "app" }
        guard applications.count == 1, let app = applications.first else {
            throw GuestDeveloperToolsError("The Apple archive must contain one Xcode application.")
        }
        var info = stat()
        guard lstat(app.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            throw GuestDeveloperToolsError("The archive did not contain a real Xcode application.")
        }
        _ = try verifyXcode(app)
        let signature = try commands.run("/usr/bin/codesign", ["--display", "--verbose=4", app.path]).output
        guard let line = signature.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("CDHash=") }) else {
            throw GuestDeveloperToolsError("The Apple application signature could not be identified.")
        }
        let codeHash = String(line.dropFirst("CDHash=".count)).lowercased()
        guard Self.validCodeHash(codeHash) else { throw GuestDeveloperToolsError("The Xcode code hash is invalid.") }
        return (app, codeHash)
    }

    func installXcode(_ candidate: URL, codeHash: String, owner: uid_t) throws -> GuestDeveloperToolsReport.Result {
        let destination = URL(filePath: "/Applications/Xcode.app", directoryHint: .isDirectory)
        var existing = stat()
        guard lstat(destination.path, &existing) == -1, errno == ENOENT else {
            throw GuestDeveloperToolsError("Move the existing Xcode.app aside before installing another version.")
        }
        var source = stat()
        guard Self.validCodeHash(codeHash), lstat(candidate.path, &source) == 0,
            source.st_uid == owner, source.st_mode & S_IFMT == S_IFDIR, candidate.pathExtension == "app"
        else { throw GuestDeveloperToolsError("The prepared Xcode application changed.") }
        let protected = commands.work.appending(path: "Verified-Xcode.app", directoryHint: .isDirectory)
        _ = try commands.run("/bin/cp", ["-cRP", candidate.path, protected.path], timeout: nil)
        let (version, build) = try verifyXcode(protected, codeHash: codeHash)
        guard renamex_np(protected.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw GuestDeveloperToolsError("Could not place Xcode in Applications without replacing another copy.")
        }
        return .init(tool: .xcode, version: version, build: build)
    }

    private func verifyXcode(_ app: URL, codeHash: String? = nil) throws -> (version: String, build: String?) {
        var requirement = "-R=anchor apple and identifier \"com.apple.dt.Xcode\""
        if let codeHash { requirement += " and cdhash H\"\(codeHash)\"" }
        _ = try commands.run("/usr/bin/codesign", ["--verify", "--strict", requirement, app.path])
        let bundle = Bundle(url: app)
        let info = bundle?.infoDictionary
        let guest = GuestMacOSVersion(ProcessInfo.processInfo.operatingSystemVersion)
        guard let version = info?["CFBundleShortVersionString"] as? String, GuestDetails.isVersionText(version),
            let min = info?["LSMinimumSystemVersion"] as? String, let minimum = GuestMacOSVersion(min), guest >= minimum
        else { throw GuestDeveloperToolsError("This Xcode archive requires a different macOS version.") }
        let versionPlist = app.appending(path: "Contents/version.plist")
        let plist = try? Data(contentsOf: versionPlist)
        let buildInfo = plist.flatMap { data in
            try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        }
        let build = (buildInfo?["ProductBuildVersion"] as? String).flatMap { GuestDetails.isVersionText($0) ? $0 : nil }
        return (version, build)
    }

    private static func validCodeHash(_ hash: String) -> Bool {
        hash.utf8.count == 40 && hash.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}
