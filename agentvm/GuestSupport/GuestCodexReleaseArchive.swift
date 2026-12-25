import Foundation

enum GuestCodexReleaseArchive {
    static let executable = "codex-aarch64-apple-darwin"
    static let filename = "codex-package-aarch64-apple-darwin.tar.gz"
    static let releases = URL(string: "https://github.com/openai/codex/releases/latest")!

    static func matchesListing(_ listing: Data) -> Bool {
        listing == Data("\(executable)\n".utf8)
    }

    static let maximumBytes = 768 * 1024 * 1024
    static let maximumListingBytes = 64 * 1024
    static let serverPath = "bin/codex-exec-server"

    static func requiresServerCheck(declared: String?, present: Bool) throws -> Bool {
        guard declared == nil || declared == serverPath else {
            throw GuestDeveloperToolsError("The Codex package manifest has an invalid executor path.")
        }
        return present || declared != nil
    }

    struct Member: Equatable {
        let path: String
        let bytes: Int
        var signed: Bool {
            path.hasPrefix("bin/") || path == "codex-path/rg" || path.hasSuffix(".dylib")
                || path == "codex-resources/voice/bin/codex-voice-host"
        }
    }

    static func members(_ listing: Data) throws -> [Member] {
        let invalid = GuestDeveloperToolsError("Choose the full Apple silicon Codex package from OpenAI.")
        guard listing.count <= maximumListingBytes, let text = String(data: listing, encoding: .utf8)
        else { throw invalid }
        var names = Set<String>()
        var members: [Member] = []
        var total = 0
        for line in text.split(separator: "\n") {
            let fields = line.split(separator: " ", maxSplits: 8)
            guard fields.count == 9, fields[0].count == 10, let size = Int(fields[4]), size >= 0,
                size <= maximumBytes - total, names.count < 256
            else { throw invalid }
            let path = String(fields[8])
            guard names.insert(path).inserted else { throw invalid }
            if fields[0].first == "d", size == 0, path.hasSuffix("/") { continue }
            guard fields[0].first == "-", size > 0, validPath(path) else { throw invalid }
            members.append(Member(path: path, bytes: size))
            total += size
        }
        let required = ["codex-package.json", "bin/codex", "bin/codex-code-mode-host", "codex-path/rg"]
        guard required.allSatisfy(names.contains) else { throw invalid }
        return members
    }

    private static func validPath(_ path: String) -> Bool {
        let standard = [
            "codex-package.json", "bin/codex", "bin/codex-code-mode-host", serverPath, "codex-path/rg",
        ]
        if standard.contains(path) { return true }
        guard path.hasPrefix("codex-resources/voice/"), path.count <= 192 else { return false }
        let tail = path.dropFirst("codex-resources/voice/".count)
        if ["bin/codex-voice-host", "NOTICE.md", "manifest.json", "runtime.json", "sources.json"].contains(tail) {
            return true
        }
        return tail.wholeMatch(of: /(?:lib|plugins)\/lib[A-Za-z0-9._+-]+\.dylib/) != nil
            || tail.wholeMatch(of: /licenses\/[A-Za-z0-9._+-]+\.(?:txt|md)/) != nil
    }
}
