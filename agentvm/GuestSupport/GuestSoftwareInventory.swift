import Foundation

struct GuestSoftwareInventory: Codable, Equatable, Sendable {
    struct Entry: Codable, Equatable, Identifiable, Sendable {
        let id: String
        let name: String
        let version: String?
        var managed: Bool?
        var build: String?

        var isValid: Bool {
            !id.isEmpty && id.utf8.count <= 255 && !name.isEmpty && name.utf8.count <= 255
                && !id.contains("/") && !name.contains("/")
                && id.rangeOfCharacter(from: .controlCharacters) == nil
                && name.rangeOfCharacter(from: .controlCharacters) == nil
                && (version.map(GuestDetails.isVersionText) ?? true)
                && (build.map(GuestDetails.isVersionText) ?? true)
        }
    }

    let observedAt: Date
    let entries: [Entry]
    var packages: GuestPackageTools.Snapshot?
    var packagesObservedAt: Date?
    var check: Check?

    struct Check: Codable, Equatable, Sendable {
        let id: UUID
        let session: GuestShutdown.Session
        let system: VMGuestSystem
    }

    var complete: Bool {
        packages?.incomplete == false && packagesObservedAt == nil && check?.system.version != nil
    }

    var packageDate: Date? { packages == nil ? nil : packagesObservedAt ?? observedAt }

    static func updated(
        entries: [Entry]?, packages: GuestPackageTools.Snapshot?, previous: Self?, at date: Date
    ) -> Self {
        var result = Self(
            observedAt: entries == nil ? previous?.observedAt ?? date : date,
            entries: entries ?? previous?.entries ?? [], packages: packages)
        if entries == nil { result.packagesObservedAt = date }
        return result
    }

    var isValid: Bool {
        entries.count <= 256 && entries.allSatisfy(\.isValid) && Set(entries.map(\.id)).count == entries.count
            && (packages?.isValid ?? true)
    }

    static func applications(in directories: [URL]) throws -> [Entry] {
        var apps: [String: Entry] = [:]
        for directory in directories {
            let children: [URL]
            do {
                children = try FileManager.default.contentsOfDirectory(
                    at: directory, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                    options: [.skipsHiddenFiles])
            } catch CocoaError.fileReadNoSuchFile {
                continue
            }
            for url in children where url.pathExtension.lowercased() == "app" {
                let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard values.isDirectory == true, values.isSymbolicLink != true else { continue }
                guard let plist = GuestToolInstallation.boundedPlist(at: url.appending(path: "Contents/Info.plist")),
                    let id = plist["CFBundleIdentifier"] as? String
                else { throw GuestDeveloperToolsError("Could not read all installed applications.") }
                guard id != "local.agentctl.AgentVM.Guest", id != "com.apple.dt.Xcode" else { continue }
                let name = url.deletingPathExtension().lastPathComponent
                let version = plist["CFBundleShortVersionString"] as? String
                let release = version.flatMap { GuestDetails.isVersionText($0) ? $0 : nil }
                let app = Entry(id: id, name: name, version: release)
                guard app.isValid else { continue }
                apps[id] = app
            }
        }
        return apps.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func read(from directory: URL) -> Self? {
        let location = directory.appending(path: "software.json")
        guard let (file, bytes) = try? GuestDeveloperToolsJob.openFile(location), bytes <= 65_536,
            let data = try? file.read(upToCount: Int(bytes)),
            let inventory = try? JSONDecoder().decode(Self.self, from: data), inventory.isValid
        else { return nil }
        return inventory
    }
}
