import Darwin
import Foundation

enum GuestDeveloperTool: String, Codable, CaseIterable, Identifiable, Sendable {
    case xcode, commandLineTools, homebrew, codex

    static let installationOrder: [Self] = [.commandLineTools, .xcode, .homebrew, .codex]

    var id: Self { self }

    var supportsOnlineInstallation: Bool { self != .xcode }
    var supportsLocalInstaller: Bool { self != .codex }

    var onlineInstallerTitle: String {
        self == .commandLineTools ? "macOS Installer (Online)" : "Official Online Installer"
    }

    var title: String {
        switch self {
        case .xcode: "Xcode"
        case .commandLineTools: "Command Line Tools"
        case .homebrew: "Homebrew"
        case .codex: "Codex CLI"
        }
    }

    var extensions: [String] {
        switch self {
        case .xcode: ["xip", "aea"]
        case .commandLineTools: ["dmg", "pkg"]
        case .homebrew: ["pkg"]
        case .codex: []
        }
    }

    struct Installer: Equatable, Sendable {
        let url: URL
        let format: String

        var systemApp: URL {
            let path =
                switch format {
                case "dmg": "/System/Library/CoreServices/DiskImageMounter.app"
                case "pkg": "/System/Library/CoreServices/Installer.app"
                default: "/System/Library/CoreServices/Applications/Archive Utility.app"
                }
            return URL(filePath: path, directoryHint: .isDirectory)
        }

        var action: String {
            switch format {
            case "dmg": "Open Disk Image"
            case "pkg": "Open Installer"
            default: "Open Archive"
            }
        }

        var nextStep: String {
            switch format {
            case "dmg": "Open the Command Line Tools package on the mounted disk and finish in Installer."
            case "pkg": "Finish the installation in Installer."
            default: "Finish expanding in Archive Utility, then move Xcode to Applications."
            }
        }
    }

    func installer(at url: URL) throws -> Installer {
        guard supportsLocalInstaller else {
            throw GuestDeveloperToolsError("Choose the online installer for \(title).")
        }
        let format = url.pathExtension.lowercased()
        guard url.isFileURL, extensions.contains(format) else {
            let formats = extensions.map { ".\($0)" }.joined(separator: " or ")
            throw GuestDeveloperToolsError("Choose a \(formats) file for \(title).")
        }
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0,
            FileManager.default.isReadableFile(atPath: url.path)
        else { throw GuestDeveloperToolsError("Choose a readable installer file.") }
        return Installer(url: url, format: format)
    }
}

struct GuestDeveloperToolsError: LocalizedError {
    let message: String

    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
