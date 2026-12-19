import Foundation

enum VMRestoreImageReleaseService {
    struct Catalog {
        let offers: [VMRestoreImageOffer]
        let latestPerMajor: [VMRestoreImageOffer]
        let checkedAt: Date
        fileprivate let payload: Data
    }

    private struct Device: Decodable {
        let identifier: String
        let firmwares: [Release]
    }

    private struct Release: Decodable {
        let identifier: String
        let version: String
        let buildid: String
        let filesize: Int64
        let url: String

        var offer: VMRestoreImageOffer? {
            guard identifier == model, filesize > 0,
                buildid.range(of: #"\A[0-9]{2}[A-Z][0-9]+\z"#, options: .regularExpression) != nil,
                version.range(of: #"\A[0-9]+\.[0-9]+(?:\.[0-9]+)?\z"#, options: .regularExpression) != nil,
                let url = URL(string: url)
            else { return nil }
            let components = version.split(separator: ".")
            let numbers = components.compactMap { Int($0) }
            guard numbers.count == components.count, numbers[0] >= 12 else { return nil }
            let version = OperatingSystemVersion(
                majorVersion: numbers[0], minorVersion: numbers[1], patchVersion: numbers.count == 3 ? numbers[2] : 0)
            let offer = VMRestoreImageOffer(
                version: version, build: buildid, url: url, source: .catalogRelease(bytes: filesize))
            return offer.hasValidDownloadURL ? offer : nil
        }
    }

    private struct StoredCatalog: Codable {
        let payload: Data
        let checkedAt: Date
    }

    private static let model = "VirtualMac2,1"
    private static let endpoint = URL(string: "https://api.ipsw.me/v4/ipsw/device/VirtualMac2,1")!
    private static let maximumBytes = 256 * 1024
    private static let storageKey = "IPSWmeRestoreImageCatalog"

    static func fetch() async throws -> Catalog {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 12
        configuration.timeoutIntervalForResource = 15
        configuration.httpShouldSetCookies = false
        let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(from: endpoint)
        guard let response = response as? HTTPURLResponse, response.url == endpoint else {
            throw AgentVMError("IPSW.me returned an unexpected catalog response.")
        }
        if response.statusCode == 429 { throw AgentVMError("IPSW.me is limiting requests. Try again later.") }
        guard response.statusCode == 200 else { throw AgentVMError("IPSW.me could not provide the version list.") }
        guard response.expectedContentLength <= Int64(maximumBytes) else {
            throw AgentVMError("The IPSW.me catalog is too large.")
        }
        var payload = Data()
        for try await byte in bytes {
            guard payload.count < maximumBytes else { throw AgentVMError("The IPSW.me catalog is too large.") }
            payload.append(byte)
        }
        return try decode(payload, checkedAt: .now)
    }

    static func decode(_ payload: Data, checkedAt: Date) throws -> Catalog {
        guard payload.count <= maximumBytes else { throw AgentVMError("The IPSW.me catalog is too large.") }
        let device = try JSONDecoder().decode(Device.self, from: payload)
        guard device.identifier == model else { throw AgentVMError("IPSW.me returned a different device catalog.") }
        var seen = Set<VMRestoreImageCatalog.Key>()
        let unique = device.firmwares.compactMap(\.offer).filter {
            seen.insert(VMRestoreImageCatalog.Key($0.version, build: $0.build)).inserted
        }
        let offers = unique.sorted {
            let first = VMRestoreImageCatalog.Key($0.version, build: $0.build)
            let second = VMRestoreImageCatalog.Key($1.version, build: $1.build)
            return first > second
        }
        guard !offers.isEmpty else { throw AgentVMError("IPSW.me did not list any Apple virtual Mac restore images.") }
        var majors = Set<Int>()
        let latest = offers.filter { majors.insert($0.version.majorVersion).inserted }
        return Catalog(offers: offers, latestPerMajor: latest, checkedAt: checkedAt, payload: payload)
    }

    static func cached(in preferences: UserDefaults = .standard) -> Catalog? {
        guard let data = preferences.data(forKey: storageKey),
            let saved = try? PropertyListDecoder().decode(StoredCatalog.self, from: data)
        else { return nil }
        return try? decode(saved.payload, checkedAt: saved.checkedAt)
    }

    static func save(_ catalog: Catalog, in preferences: UserDefaults = .standard) {
        let snapshot = StoredCatalog(payload: catalog.payload, checkedAt: catalog.checkedAt)
        if let data = try? PropertyListEncoder().encode(snapshot) { preferences.set(data, forKey: storageKey) }
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) { completionHandler(nil) }
    }
}
