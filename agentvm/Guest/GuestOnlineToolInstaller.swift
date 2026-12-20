import Darwin
import Foundation

struct GuestOnlineInstallUncertain: LocalizedError {
    var errorDescription: String? {
        "Homebrew may still be running in guest Terminal. Finish it before retrying setup."
    }
}

@MainActor
struct GuestOnlineToolInstaller {
    let commands: GuestDeveloperToolsCommand

    func install(_ tool: GuestDeveloperTool) throws -> GuestDeveloperToolsReport.Result {
        switch tool {
        case .commandLineTools:
            try installCommandLineTools()
        case .homebrew:
            try installHomebrew()
        case .codex:
            try installCodex()
        case .xcode:
            throw GuestDeveloperToolsError("Choose a local installer for \(tool.title).")
        }
    }

    private func installCommandLineTools() throws -> GuestDeveloperToolsReport.Result {
        if let result = try commandLineToolsResult() { return result }
        let request = try commands.run("/usr/bin/xcode-select", ["--install"], acceptFailure: true)
        if request.status != 0 && !request.output.contains("install requested") {
            if let result = try commandLineToolsResult() { return result }
            throw GuestDeveloperToolsError("macOS could not open the Command Line Tools installer. Check networking.")
        }
        let deadline = ContinuousClock.now + .seconds(900)
        while ContinuousClock.now < deadline {
            if let result = try commandLineToolsResult() { return result }
            Thread.sleep(forTimeInterval: 2)
        }
        throw GuestDeveloperToolsError("Check the macOS Command Line Tools installer, then retry setup.")
    }

    private func commandLineToolsResult() throws -> GuestDeveloperToolsReport.Result? {
        let receipt = ["--pkg-info-plist", "com.apple.pkg.CLTools_Executables"]
        guard FileManager.default.isExecutableFile(atPath: GuestToolInstallation.cltCompiler),
            FileManager.default.fileExists(atPath: GuestToolInstallation.cltSDK),
            let output = try? commands.run("/usr/sbin/pkgutil", receipt).output,
            let version = GuestToolInstallation.cltVersion(from: Data(output.utf8))
        else { return nil }
        let scratch = commands.work.appending(path: "clt-check-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: scratch) }
        guard (try? GuestDeveloperToolsWorker.verifyCLT(.init(work: scratch))) != nil else { return nil }
        return .init(tool: .commandLineTools, version: version)
    }

    private func installHomebrew() throws -> GuestDeveloperToolsReport.Result {
        do {
            return try installAndVerifyHomebrew()
        } catch let error where error.localizedDescription.contains("xcodebuild -license accept") {
            throw GuestDeveloperToolsError("Open Xcode in the VM to review its license, then retry Homebrew.")
        }
    }

    private func installAndVerifyHomebrew() throws -> GuestDeveloperToolsReport.Result {
        let brew = GuestHomebrewPackage.executable
        let environment = GuestHomebrewPackage.toolchainEnvironment + ["HOMEBREW_NO_ANALYTICS=1"]
        if FileManager.default.isExecutableFile(atPath: brew) {
            _ = try commands.run("/usr/bin/env", environment + [brew, "update"], timeout: .seconds(600))
        } else {
            let address = "https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh"
            let installer = try download(address, for: .homebrew)
            try runHomebrewInGuestTerminal(installer, environment: environment)
        }
        let arguments = environment + ["HOMEBREW_NO_AUTO_UPDATE=1", brew, "--version"]
        let output = try commands.run("/usr/bin/env", arguments, timeout: .seconds(20)).output
        guard let version = GuestToolInstallation.reportedVersion(output, prefix: "Homebrew ") else {
            throw GuestDeveloperToolsError("Could not verify Homebrew. Check the guest’s developer tools and retry.")
        }
        return .init(tool: .homebrew, version: version)
    }

    private func runHomebrewInGuestTerminal(_ installer: URL, environment: [String]) throws {
        let launch = commands.work.appending(path: "Install Homebrew.command")
        let result = commands.work.appending(path: "homebrew-exit-status")
        let started = commands.work.appending(path: "homebrew-started")
        let script = """
            #!/bin/bash
            set -C
            result=\(quote(result.path))
            started=\(quote(started.path))
            printf '%s\\n' "$$" > "$started" || exit 1
            trap 'status=$?; printf "%s\\n" "$status" > "$result.tmp" && /bin/mv "$result.tmp" "$result"' EXIT
            trap 'exit 130' INT TERM HUP
            /usr/bin/env \(environment.map(quote).joined(separator: " ")) /bin/bash \(quote(installer.path))
            """
        try Data(script.utf8).write(to: launch, options: .withoutOverwriting)
        guard chmod(launch.path, 0o700) == 0 else {
            throw GuestDeveloperToolsError("Could not open the Homebrew installer in the guest’s Terminal.")
        }
        let terminal = "/System/Applications/Utilities/Terminal.app"
        _ = try commands.run("/usr/bin/open", ["-a", terminal, launch.path])
        let deadline = ContinuousClock.now + .seconds(900)
        while ContinuousClock.now < deadline {
            if let (file, size) = try? GuestDeveloperToolsJob.openFile(result) {
                defer { try? file.close() }
                if size <= 8, let data = try file.read(upToCount: 8) {
                    let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    if let status = Int(text) {
                        guard status == 0 else {
                            throw GuestDeveloperToolsError("The installer stopped. Review Homebrew in guest Terminal.")
                        }
                        return
                    }
                }
            }
            Thread.sleep(forTimeInterval: 1)
        }
        throw GuestOnlineInstallUncertain()
    }

    private func installCodex() throws -> GuestDeveloperToolsReport.Result {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let binary = GuestToolInstallation.codexExecutable
        let standalone = home.appending(path: ".codex/packages/standalone", directoryHint: .isDirectory)
        var binaryInfo = stat()
        let installed = lstat(binary.path, &binaryInfo) == 0
        guard installed || errno == ENOENT else {
            throw GuestDeveloperToolsError("Could not inspect the Codex CLI path.")
        }
        let managedPath = standalone.resolvingSymlinksInPath().path + "/"
        let managed = binary.resolvingSymlinksInPath().path.hasPrefix(managedPath)
        let packageManagers = ["/opt/homebrew/bin/codex", "/usr/local/bin/codex"]
        guard installed ? managed : !packageManagers.contains(where: FileManager.default.isExecutableFile) else {
            throw GuestDeveloperToolsError("Update the existing Codex CLI through its original installer.")
        }
        let script = try download("https://chatgpt.com/codex/install.sh", for: .codex)
        let shellPath = getpwuid(geteuid())?.pointee.pw_shell
        let shell = shellPath.map { String(cString: $0) } ?? "/bin/zsh"
        let arguments = ["CODEX_NON_INTERACTIVE=true", "SHELL=\(shell)", "/bin/sh", script.path]
        _ = try commands.run("/usr/bin/env", arguments, timeout: .seconds(600))
        guard binary.resolvingSymlinksInPath().path.hasPrefix(managedPath) else {
            throw GuestDeveloperToolsError("The Codex installer did not publish its standalone executable.")
        }
        let output = try commands.run(binary.path, ["--version"], timeout: .seconds(20)).output
        guard let version = GuestToolInstallation.reportedVersion(output, prefix: "codex-cli ") else {
            throw GuestDeveloperToolsError("Could not verify the installed Codex CLI version.")
        }
        return .init(tool: .codex, version: version)
    }

    private func download(_ address: String, for tool: GuestDeveloperTool) throws -> URL {
        let script = commands.work.appending(path: "\(tool.rawValue)-installer.sh")
        let arguments = [
            "--disable", "--fail", "--silent", "--show-error", "--location",
            "--proto", "=https", "--proto-redir", "=https",
            "--connect-timeout", "15", "--max-time", "90", "--max-filesize", "1048576",
            "--write-out", "%{http_code}",
            "--output", script.path, address,
        ]
        do {
            let response = try commands.run("/usr/bin/curl", arguments, timeout: .seconds(100)).output
            let (file, size) = try GuestDeveloperToolsJob.openFile(script)
            defer { try? file.close() }
            guard response == "200", size <= 1_048_576 else {
                throw GuestDeveloperToolsError("The official installer download was incomplete.")
            }
        } catch {
            throw GuestDeveloperToolsError("Could not download \(tool.title). Check guest internet access and retry.")
        }
        return script
    }

    private func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
