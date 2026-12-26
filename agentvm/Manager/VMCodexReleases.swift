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
    private static let pageSize = 10
    private static let pageLimit = 6
    private static let unavailable = "The Codex release list is unavailable. Try again or import an installer."
    private static let noMatch = "No matching Codex package is available. Choose another version or import it."

    static func url(_ offer: GuestCodexOffer) -> URL {
        let base = URL(string: "https://github.com/openai/codex/releases/download/")!
        return base.appending(path: "rust-v\(offer.version)").appending(path: GuestCodexReleaseArchive.filename)
    }

    private static func decode(_ data: Data, exact: String?) throws -> (count: Int, offers: [GuestCodexOffer]) {
        guard data.count <= maximumBytes else { throw AgentVMError("The Codex release list is too large.") }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let releases =
            try exact == nil
            ? decoder.decode([Release].self, from: data) : [decoder.decode(Release.self, from: data)]
        let offers = releases.compactMap(\.offer)
        guard Set(offers.map(\.version)).count == offers.count else { throw AgentVMError(unavailable) }
        if let exact, offers.first?.version != exact { throw AgentVMError(noMatch) }
        let sorted = offers.sorted { $0.version.compare($1.version, options: .numeric) == .orderedDescending }
        return (releases.count, sorted)
    }

    nonisolated(nonsending) static func search(
        exact: String? = nil, read: (String) async throws -> Data
    ) async throws -> [GuestCodexOffer] {
        if let exact, !GuestInstallerItem.isVersion(exact) { throw AgentVMError("Choose a valid Codex version.") }
        let deadline = ContinuousClock.now + .seconds(60)
        for page in 1...pageLimit {
            try Task.checkCancellation()
            guard .now < deadline else { throw AgentVMError(unavailable) }
            let path = exact.map { "/tags/rust-v\($0)" } ?? "?per_page=\(pageSize)&page=\(page)"
            let data = try await read(path)
            try Task.checkCancellation()
            guard .now < deadline else { throw AgentVMError(unavailable) }
            let result = try decode(data, exact: exact)
            guard result.count <= pageSize else { throw AgentVMError(unavailable) }
            if !result.offers.isEmpty { return result.offers }
            if result.count < pageSize { throw AgentVMError(noMatch) }
        }
        throw AgentVMError("No compatible package in the releases checked. Use Find Version or check again.")
    }

    static func fetch(exact: String? = nil) async throws -> [GuestCodexOffer] {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 20
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            return try await search(exact: exact) { path in
                guard let source = URL(string: endpoint + path) else { throw AgentVMError(unavailable) }
                return try await read(source, session: session)
            }
        } catch let error as AgentVMError {
            throw error
        } catch {
            try Task.checkCancellation()
            throw AgentVMError(unavailable)
        }
    }

    private static func read(_ source: URL, session: URLSession) async throws -> Data {
        let (bytes, response) = try await session.bytes(from: source)
        guard let http = response as? HTTPURLResponse, http.url == source, http.statusCode == 200,
            http.expectedContentLength <= maximumBytes
        else { throw AgentVMError(unavailable) }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maximumBytes else { throw AgentVMError("The Codex release list is too large.") }
            data.append(byte)
        }
        return data
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) { completionHandler(nil) }
    }
}
