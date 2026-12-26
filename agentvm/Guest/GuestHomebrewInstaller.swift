import Darwin
import Foundation

struct GuestHomebrewInstaller {
    let commands: GuestDeveloperToolsCommand

    func install(_ archive: GuestInstallerFile, owner: uid_t) throws -> GuestDeveloperToolsReport.Result {
        let signature = try commands.run("/usr/sbin/pkgutil", ["--check-signature", archive.checkedURL().path]).output
        guard GuestHomebrewPackage.isTrustedSignature(signature) else {
            throw GuestDeveloperToolsError("Choose an official Homebrew package with a trusted Developer ID signature.")
        }
        let expected = try packageRelease(archive)
        var info = stat()
        if lstat(GuestHomebrewPackage.prefix, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == owner, try receiptVersion() == expected else {
                throw GuestDeveloperToolsError("This VM has an existing Homebrew prefix. Use a fresh VM to install.")
            }
            return .init(tool: .homebrew, version: expected)
        } else {
            guard errno == ENOENT else { throw GuestDeveloperToolsError("Could not inspect the Homebrew prefix.") }
            try checkPrefixParent()
            let override = "/private/var/tmp/.homebrew_pkg_user.plist"
            guard lstat(override, &info) != 0, errno == ENOENT, GuestDeveloperToolsWorker.consoleUser(matches: owner)
            else {
                throw GuestDeveloperToolsError("Use the approved guest account without a Homebrew user override.")
            }
            _ = try commands.run(
                "/usr/sbin/installer", ["-pkg", archive.checkedURL().path, "-target", "/"], timeout: nil)
            guard try receiptVersion() == expected,
                lstat(GuestHomebrewPackage.prefix, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == owner
            else { throw GuestDeveloperToolsError("The Homebrew receipt or install owner does not match this setup.") }
        }
        return .init(tool: .homebrew, version: expected, freshHomebrewPackage: expected)
    }

    func verifyVersion(_ result: GuestDeveloperToolsReport.Result) throws -> String {
        let brew = GuestHomebrewPackage.executable
        guard geteuid() != 0, GuestDeveloperToolsWorker.consoleUser(matches: geteuid()),
            FileManager.default.isExecutableFile(atPath: brew)
        else {
            throw GuestDeveloperToolsError("Homebrew must be verified from the signed-in guest account.")
        }
        let output = try commands.run(
            "/usr/bin/env", ["HOMEBREW_NO_AUTO_UPDATE=1", "HOMEBREW_NO_ANALYTICS=1", brew, "--version"],
            timeout: .seconds(15)
        ).output
        if output.contains("(shallow or no git repository)") {
            throw GuestDeveloperToolsError(
                "Homebrew is installed. Install Command Line Tools separately or select a working Xcode "
                    + "developer directory, then retry setup.")
        }
        guard let expected = result.version,
            let version = GuestHomebrewPackage.installedVersion(
                output: output, package: expected, receipt: try receiptVersion(),
                freshlyInstalled: result.freshHomebrewPackage == expected)
        else {
            throw GuestDeveloperToolsError("Could not verify Homebrew against the selected package and receipt.")
        }
        return version
    }

    private func checkPrefixParent() throws {
        var info = stat()
        if lstat("/opt", &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == 0, info.st_mode & 0o022 == 0 else {
                throw GuestDeveloperToolsError("Homebrew requires a system-owned /opt directory.")
            }
        } else if errno != ENOENT {
            throw GuestDeveloperToolsError("Could not inspect the Homebrew install location.")
        }
    }

    private func packageRelease(_ archive: GuestInstallerFile) throws -> String {
        let metadata = commands.work.appending(path: "HomebrewMetadata", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: false)
        let entries = ["^Distribution$", "^Homebrew\\.pkg/PackageInfo$"]
        _ = try commands.run("/usr/bin/xar", ["-x", "-f", archive.checkedURL().path, "-C", metadata.path] + entries)
        let distribution = try readMetadata(metadata.appending(path: "Distribution"))
        let component = try readMetadata(metadata.appending(path: "Homebrew.pkg/PackageInfo"))
        let guest = GuestMacOSVersion(ProcessInfo.processInfo.operatingSystemVersion)
        guard let version = GuestHomebrewPackage.release(distribution: distribution, component: component, guest: guest)
        else {
            throw GuestDeveloperToolsError("Choose an official Homebrew 7.0.4 or later package for this macOS version.")
        }
        return version
    }

    private func readMetadata(_ url: URL) throws -> Data {
        let (file, size) = try GuestDeveloperToolsJob.openFile(url)
        defer { try? file.close() }
        let limit = 131_072
        guard size <= Int64(limit), let data = try file.read(upToCount: limit + 1), data.count <= limit else {
            throw GuestDeveloperToolsError("Could not read the Homebrew package metadata.")
        }
        return data
    }

    private func receiptVersion() throws -> String? {
        let receipt = try commands.run("/usr/sbin/pkgutil", ["--pkg-info-plist", GuestHomebrewPackage.receipt]).output
        return GuestToolInstallation.packageVersion(from: Data(receipt.utf8), receipt: GuestHomebrewPackage.receipt)
    }
}
