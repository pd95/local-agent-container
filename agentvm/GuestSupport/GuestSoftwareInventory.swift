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
        var systemOffers: [VMGuestSystem]?

        static func softwareUpdateList(_ data: Data) -> [VMGuestSystem]? {
            guard let text = String(data: data, encoding: .utf8), data.count <= 256 * 1024 else { return nil }
            let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            let prefix = "* Label: macOS "
            let labels = lines.indices.filter { lines[$0].hasPrefix(prefix) }
            if lines.contains("No new software available.") {
                let allowed = ["Software Update Tool", "Finding available software", "No new software available."]
                return lines.allSatisfy(allowed.contains) ? [] : nil
            }
            guard !labels.isEmpty, labels.count <= 8 else { return nil }
            var offers: [VMGuestSystem] = []
            for index in labels {
                let label = lines[index].dropFirst("* Label: ".count)
                let pattern = /macOS (?:[A-Za-z]+(?: [A-Za-z]+)* )?([0-9]+(?:\.[0-9]+){1,2})-([0-9]+[A-Z][0-9]+[a-z]?)/
                guard let match = label.wholeMatch(of: pattern),
                    index + 1 < lines.count
                else { return nil }
                let release = String(match.1)
                let build = String(match.2)
                let fields = lines[index + 1].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                guard fields.first == "Title: \(label.dropLast(build.count + 1))",
                    fields.filter({ $0.hasPrefix("Version:") }) == ["Version: \(release)"],
                    fields.filter({ $0.hasPrefix("Action:") }) == ["Action: restart"],
                    GuestDetails.isVersionText(build), GuestMacOSVersion(release) != nil
                else { return nil }
                let offer = VMGuestSystem(release: release, build: build)
                guard !offers.contains(offer) else { return nil }
                offers.append(offer)
            }
            return offers
        }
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
            && (check?.systemOffers.map { offers in
                offers.count <= 8 && offers.allSatisfy { $0.version != nil && $0.build != nil }
            } ?? true)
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
