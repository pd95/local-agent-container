import Foundation

enum GuestCodexReleaseArchive {
    static let executable = "codex-aarch64-apple-darwin"
    static let filename = "\(executable).tar.gz"
    static let releases = URL(string: "https://github.com/openai/codex/releases/latest")!

    static func matchesListing(_ listing: Data) -> Bool {
        listing == Data("\(executable)\n".utf8)
    }
}
