import Foundation
import SwiftUI

struct GuestInstallerPicker: View {
    enum Source {
        case library, download, online
    }

    let items: [GuestInstallerItem]
    @Binding var product: GuestDeveloperTool?
    @Binding var selection: String?
    @Binding var source: Source
    @Binding var latestCompatible: Bool
    let queue: GuestInstallationQueue?
    @Binding var replacement: UUID?
    var recovery: GuestInstallationQueue.Job?
    var showRecoveryFeedback = true

    static func selected(
        in items: [GuestInstallerItem], product: GuestDeveloperTool?, id: String?
    ) -> GuestInstallerItem? {
        items.first { $0.id == id && $0.kind.tool == product }
    }

    private var choices: [GuestInstallerItem] {
        if let recovery { return items.filter { $0.kind == recovery.media?.kind } }
        return items.filter { $0.kind.tool == product }
    }

    var body: some View {
        let choice = Binding(
            get: { product },
            set: { value in
                product = value
                source = .library
                latestCompatible = false
                replacement = nil
                selection = items.first { $0.kind.tool == value }?.id
            })
        if let recovery {
            Text("Replace \(recovery.media?.name ?? recovery.target.title) for this job.")
                .fixedSize(horizontal: false, vertical: true)
        } else {
            Picker("Product", selection: choice) {
                ForEach(GuestDeveloperTool.installationOrder) { tool in
                    Text(tool.title).tag(Optional(tool))
                }
                Text("Apps, Packages & Files").tag(nil as GuestDeveloperTool?)
            }
            .onChange(of: selection) { replacement = nil }
            .onChange(of: source) { replacement = nil }
        }
        if recovery == nil, let product, product.supportsOnlineInstallation {
            Picker("Source", selection: $source) {
                Text("Installer Library").tag(Source.library)
                if product == .codex { Text("Download on Mac").tag(Source.download) }
                Text("Install Online in Guest").tag(Source.online)
            }
        }
        if source == .online, let product {
            Text("Requires Guest networking. The job waits while the VM is disconnected.")
                .foregroundStyle(.secondary)
            switch product {
            case .commandLineTools: Text("Approve the macOS installer in Guest.")
            case .homebrew: Text("Requires developer tools. Approve installation in Guest Terminal if prompted.")
            case .codex: Text("Guest runs the official Codex CLI installer for the signed-in user.")
            case .xcode: EmptyView()
            }
        }
        if source == .library {
            if let product, product == .commandLineTools || product == .xcode {
                Link("Browse Apple Downloads…", destination: GuestXcodeReleases.appleSearch(for: product))
            }
            if choices.isEmpty {
                Text("Add an installer to the Mac’s Installer Library, then refresh.")
                    .foregroundStyle(.secondary)
            } else {
                Picker("Installer Library", selection: $selection) {
                    Text("Choose an installer").tag(nil as String?)
                    ForEach(choices) { item in
                        Text("\(item.label) · \(item.name) · \(item.id.prefix(6))").tag(Optional(item.id))
                    }
                }
            }
            if let item = Self.selected(in: items, product: product, id: selection) {
                if showRecoveryFeedback, let recovery, queue?.canReplace(recovery, with: item) != true {
                    Text("This job changed. Close and review the queue again.").foregroundStyle(.secondary)
                }
                if recovery == nil, let queue, !queue.replacements(for: item).isEmpty {
                    Picker("Installation", selection: $replacement) {
                        Text("New job").tag(nil as UUID?)
                        ForEach(queue.replacements(for: item)) { job in
                            Text("Retry \(job.target.title) · \(job.id.uuidString.prefix(6))").tag(Optional(job.id))
                        }
                    }
                }
                switch item.kind {
                case .xcode:
                    XcodeAgreementNotice()
                    Text("Approve the installation in Guest.").foregroundStyle(.secondary)
                case .homebrew:
                    Text(GuestInstallerItem.homebrewNotice).foregroundStyle(.secondary)
                    Text("Approve the installation in Guest.").foregroundStyle(.secondary)
                case .commandLineTools:
                    Text("Approve the installation in Guest.").foregroundStyle(.secondary)
                case .pkg, .manual:
                    Text("Finish in Guest and check the result manually.").foregroundStyle(.secondary)
                default: EmptyView()
                }
            }
        }
    }
}

struct GuestInstallerItem: Codable, Equatable, Identifiable, Sendable {
    static let homebrewNotice =
        "When connected, the Homebrew package may download and install a newer stable version."

    enum Kind: String, Codable, Sendable {
        case codex, xcode, commandLineTools, homebrew, app, zip, dmg, pkg, manual

        var tool: GuestDeveloperTool? { GuestDeveloperTool(rawValue: rawValue) }
    }

    let id: String
    let name: String
    let version: String?
    let bytes: Int64
    var kind: Kind = .codex
    var bundleID: String?

    var product: String {
        kind.tool?.title ?? (name as NSString).deletingPathExtension
    }

    var label: String {
        let release = version ?? "Version unknown"
        return "\(product) \(release) · \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))"
    }

    var isValid: Bool {
        GuestDeveloperToolsJob.isDigest(id) && bytes > 0 && !name.isEmpty && name.utf8.count <= 255
            && !name.contains("/") && !name.contains(":") && !name.hasPrefix(".")
            && name.rangeOfCharacter(from: .controlCharacters) == nil
            && (version.map { GuestDetails.isVersionText($0) && !$0.hasPrefix(".") } ?? true)
            && (bundleID.map { kind == .app && !$0.isEmpty && $0.utf8.count <= 255 } ?? true)
    }

    static func isVersion(_ value: String) -> Bool {
        value.utf8.count <= 64 && value.wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+/) != nil
    }

    static func precedes(_ lhs: Self, _ rhs: Self) -> Bool {
        if lhs.product != rhs.product { return lhs.product.localizedStandardCompare(rhs.product) == .orderedAscending }
        if lhs.version != rhs.version {
            guard let left = lhs.version, let right = rhs.version else { return lhs.version != nil }
            return left.compare(right, options: .numeric) == .orderedDescending
        }
        return lhs.id < rhs.id
    }
}
