import Foundation

enum GuestXcodeReleases {
    struct Download: Equatable, Identifiable, Sendable {
        let url: URL
        let armOnly: Bool
        var id: URL { url }
    }

    struct Choice: Equatable, Identifiable, Sendable {
        let version: String
        let build: String
        let supportedMacOS: String
        var downloads: [Download]

        var id: String { "\(version)-\(build)" }
    }

    private struct FeedEntry: Decodable {
        struct Name: Decodable { let name: String }
        struct Version: Decodable {
            let number: String?
            let build: String?
        }
        struct OSRange: Decodable {
            struct Bound: Decodable { let number: String? }
            let minimum: Bound?
        }
        struct Link: Decodable {
            let kind: Name
            let architectures: [String]?
            let url: String
        }

        let version: Version
        let releaseKind: Name
        let supportedOSRange: OSRange?
        let links: [Link]?
    }

    private enum AppleMaximum {
        case sequoia, tahoeOne, tahoe, open

        var firstUnsupported: GuestMacOSVersion? {
            let major: Int
            let minor: Int
            switch self {
            case .sequoia: (major, minor) = (16, 0)
            case .tahoeOne: (major, minor) = (26, 2)
            case .tahoe: (major, minor) = (27, 0)
            case .open: return nil
            }
            return GuestMacOSVersion(OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: 0))
        }

        var rangeSuffix: String {
            switch self {
            case .sequoia: " through 15.x"
            case .tahoeOne: " through 26.1.x"
            case .tahoe: " through 26.x"
            case .open: " or later"
            }
        }

        // Apple's Xcode system requirements supply the upper ranges omitted by the release feed.
        init?(_ release: GuestMacOSVersion) {
            switch (release.major, release.minor) {
            case (16, 0...3): self = .sequoia
            case (16, 4): self = .tahoeOne
            case (26, 0...6): self = .tahoe
            case (27, 0...3): self = .open
            default: return nil
            }
        }
    }

    private static let endpoint = URL(string: "https://xcodereleases.com/api/1/released.json")!
    private static let appleDownloads = URL(string: "https://developer.apple.com/download/all/")!
    private static let maximumBytes = 512 * 1024

    static func fetch(for guest: GuestMacOSVersion) async throws -> [Choice] {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 12
        configuration.httpShouldSetCookies = false
        let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(from: endpoint)
        guard let response = response as? HTTPURLResponse, response.url == endpoint, response.statusCode == 200 else {
            throw GuestDeveloperToolsError("The Xcode release list is unavailable.")
        }
        let tooLarge = GuestDeveloperToolsError("The Xcode release list is too large.")
        guard response.expectedContentLength <= Int64(maximumBytes) else { throw tooLarge }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maximumBytes else { throw tooLarge }
            data.append(byte)
        }
        return try decode(data, for: guest)
    }

    static func decode(_ data: Data, for guest: GuestMacOSVersion) throws -> [Choice] {
        guard data.count <= maximumBytes else { throw GuestDeveloperToolsError("The Xcode release list is too large.") }
        var choices: [String: Choice] = [:]
        for entry in try JSONDecoder().decode([FeedEntry].self, from: data) {
            guard entry.releaseKind.name == "release", let versionText = entry.version.number,
                let version = GuestMacOSVersion(versionText),
                let maximum = AppleMaximum(version), let minimumText = entry.supportedOSRange?.minimum?.number,
                let minimum = GuestMacOSVersion(minimumText), guest >= minimum,
                maximum.firstUnsupported.map({ guest < $0 }) ?? true,
                let build = entry.version.build, GuestDetails.isVersionText(build)
            else { continue }
            let range = "macOS \(minimumText)\(maximum.rangeSuffix)"
            let links = (entry.links ?? []).compactMap { appleArchive($0, release: version) }
            var choice = Choice(version: versionText, build: build, supportedMacOS: range, downloads: [])
            if let previous = choices[choice.id], previous.supportedMacOS == range { choice = previous }
            let variants = choice.downloads + links
            choice.downloads = ["xip", "aea"].compactMap { format in
                variants.filter { $0.url.pathExtension == format }.min {
                    let first = ($0.armOnly ? 0 : 1, $0.url.absoluteString)
                    let second = ($1.armOnly ? 0 : 1, $1.url.absoluteString)
                    return first < second
                }
            }
            choices[choice.id] = choice
        }
        return choices.values.sorted { lhs, rhs in
            guard let first = GuestMacOSVersion(lhs.version), let second = GuestMacOSVersion(rhs.version) else {
                return lhs.id > rhs.id
            }
            return first == second ? lhs.build > rhs.build : first > second
        }
    }

    static func appleSearch(for tool: GuestDeveloperTool, version: String? = nil) -> URL {
        var target = URLComponents(url: appleDownloads, resolvingAgainstBaseURL: false)!
        let product = tool == .xcode ? "Xcode" : "Command Line Tools for Xcode"
        let query = version.map { "\(product) \($0)" } ?? product
        target.queryItems = [URLQueryItem(name: "q", value: query)]
        return target.url ?? appleDownloads
    }

    private static func appleArchive(_ link: FeedEntry.Link, release: GuestMacOSVersion) -> Download? {
        guard link.kind.name == "Xcode", let architectures = link.architectures, architectures.contains("arm64"),
            let components = URLComponents(string: link.url), components.scheme == "https",
            components.host == "download.developer.apple.com", components.user == nil, components.password == nil,
            components.port == nil, components.query == nil, components.fragment == nil,
            components.percentEncodedPath == components.path, let url = components.url,
            ["xip", "aea"].contains(url.pathExtension)
        else { return nil }
        let segments = components.path.split(separator: "/", omittingEmptySubsequences: false)
        let major = "Xcode_\(release.major)"
        let minor = "\(major).\(release.minor)"
        var releaseNames = ["\(minor).\(release.patch)"]
        if release.patch == 0 { releaseNames.append(minor) }
        if release.patch == 0, release.minor == 0 { releaseNames.append(major) }
        let archiveNames = releaseNames.flatMap { [$0, "\($0)_Apple_silicon", "\($0)_Universal"] }
        let archive = url.deletingPathExtension().lastPathComponent
        guard segments.count == 4, segments[0].isEmpty, segments[1] == "Developer_Tools",
            releaseNames.contains(String(segments[2])), archiveNames.contains(archive)
        else { return nil }
        return Download(url: url, armOnly: Set(architectures) == ["arm64"])
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) { completionHandler(nil) }
    }
}
