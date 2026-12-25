import Foundation

enum VMCodexReleases {
    private struct Release: Decodable {
        struct Asset: Decodable {
            let name: String
            let size: Int64
            let digest: String?
            let browserDownloadUrl: String
        }

        let tagName: String
        let draft: Bool
        let prerelease: Bool
        let assets: [Asset]

        var offer: GuestCodexOffer? {
            let prefix = "rust-v"
            guard !draft, !prerelease, tagName.hasPrefix(prefix) else { return nil }
            let version = String(tagName.dropFirst(prefix.count))
            let matching = assets.filter { $0.name == GuestCodexReleaseArchive.filename }
            guard matching.count == 1, let asset = matching.first, let digest = asset.digest,
                digest.hasPrefix("sha256:")
            else { return nil }
            let offer = GuestCodexOffer(version: version, bytes: asset.size, digest: String(digest.dropFirst(7)))
            guard offer.isValid, asset.browserDownloadUrl == url(offer).absoluteString else { return nil }
            return offer
        }
    }

    private static let endpoint = "https://api.github.com/repos/openai/codex/releases"
    private static let maximumBytes = 4 * 1024 * 1024

    static func url(_ offer: GuestCodexOffer) -> URL {
        let base = URL(string: "https://github.com/openai/codex/releases/download/")!
        return base.appending(path: "rust-v\(offer.version)").appending(path: GuestCodexReleaseArchive.filename)
    }

    static func decode(_ data: Data, exact: String? = nil) throws -> [GuestCodexOffer] {
        guard data.count <= maximumBytes else { throw AgentVMError("The Codex release list is too large.") }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let releases =
            try exact == nil
            ? decoder.decode([Release].self, from: data) : [decoder.decode(Release.self, from: data)]
        let offers = releases.compactMap(\.offer)
        guard !offers.isEmpty, Set(offers.map(\.version)).count == offers.count,
            exact == nil || offers.first?.version == exact
        else { throw AgentVMError("No matching Codex package is available. Choose another version or import it.") }
        return offers.sorted { $0.version.compare($1.version, options: .numeric) == .orderedDescending }
    }

    static func fetch(exact: String? = nil) async throws -> [GuestCodexOffer] {
        if let exact, !GuestInstallerItem.isVersion(exact) { throw AgentVMError("Choose a valid Codex version.") }
        let path = exact.map { "/tags/rust-v\($0)" } ?? "?per_page=10"
        guard let source = URL(string: endpoint + path) else { throw AgentVMError("Invalid release request.") }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(from: source)
        guard let http = response as? HTTPURLResponse, http.url == source, http.statusCode == 200,
            http.expectedContentLength <= maximumBytes
        else { throw AgentVMError("The Codex release list is unavailable. Try again or import an installer.") }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maximumBytes else { throw AgentVMError("The Codex release list is too large.") }
            data.append(byte)
        }
        return try decode(data, exact: exact)
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) { completionHandler(nil) }
    }
}
