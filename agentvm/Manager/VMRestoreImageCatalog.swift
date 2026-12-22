import Foundation

enum VMRestoreImageCatalog {
    struct Key: Codable, Hashable, Comparable {
        let major: Int
        let minor: Int
        let patch: Int
        let build: String

        init(_ version: OperatingSystemVersion, build: String) {
            major = version.majorVersion
            minor = version.minorVersion
            patch = version.patchVersion
            self.build = build
        }

        static func < (lhs: Self, rhs: Self) -> Bool {
            let leftVersion = (lhs.major, lhs.minor, lhs.patch)
            let rightVersion = (rhs.major, rhs.minor, rhs.patch)
            if leftVersion != rightVersion { return leftVersion < rightVersion }
            let order = lhs.build.compare(rhs.build, options: .numeric)
            return order == .orderedSame ? lhs.build < rhs.build : order == .orderedAscending
        }
    }

    struct Row: Identifiable {
        let id: Key
        var local: VMRestoreImageCache.Entry?
        var offer: VMRestoreImageOffer?
        var isLatest = false
        var boot: VMRestoreImageBootHistory.Receipt?

        var title: String { offer?.title ?? local?.info.title ?? id.build }
    }

    static func rows(
        cached: [VMRestoreImageCache.Entry], offers: [VMRestoreImageOffer], latest: VMRestoreImageOffer?,
        bootHistory: [Key: VMRestoreImageBootHistory.Receipt] = [:]
    ) -> [Row] {
        var rows: [Key: Row] = [:]
        for offer in offers {
            let key = Key(offer.version, build: offer.build)
            rows[key] = Row(id: key, offer: offer)
        }
        if let latest {
            let key = Key(latest.version, build: latest.build)
            rows[key, default: Row(id: key, offer: latest)].isLatest = true
        }
        for image in cached {
            let key = Key(image.info.version, build: image.info.build)
            rows[key, default: Row(id: key)].local = image
        }
        for (key, receipt) in bootHistory where receipt.image == key {
            rows[key]?.boot = receipt
        }
        return rows.values.sorted { $0.id > $1.id }
    }
}
