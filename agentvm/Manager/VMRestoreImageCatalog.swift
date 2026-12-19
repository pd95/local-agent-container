import Foundation

enum VMRestoreImageCatalog {
    struct Key: Hashable {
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
    }

    struct Row: Identifiable {
        let id: Key
        var local: VMRestoreImageCache.Entry?
        var offer: VMRestoreImageOffer?
        var isLatest = false

        var title: String { offer?.title ?? local?.info.title ?? id.build }
    }

    static func rows(cached: [VMRestoreImageCache.Entry], latest: VMRestoreImageOffer?) -> [Row] {
        var rows: [Key: Row] = [:]
        for offer in VMRestoreImageOffer.selectedReleases {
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
        return rows.values.sorted {
            let lhs = $0.id
            let rhs = $1.id
            return (lhs.major, lhs.minor, lhs.patch, lhs.build) > (rhs.major, rhs.minor, rhs.patch, rhs.build)
        }
    }
}
