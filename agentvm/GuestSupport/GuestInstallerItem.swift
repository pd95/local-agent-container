import Foundation
import SwiftUI

struct GuestInstallerPicker: View {
    let items: [GuestInstallerItem]
    @Binding var product: GuestDeveloperTool?
    @Binding var selection: String?
    @Binding var download: Bool
    @Binding var latestCompatible: Bool

    static func selected(
        in items: [GuestInstallerItem], product: GuestDeveloperTool?, id: String?
    ) -> GuestInstallerItem? {
        items.first { $0.id == id && $0.kind.tool == product }
    }

    private var choices: [GuestInstallerItem] {
        items.filter { $0.kind.tool == product }
    }

    var body: some View {
        let choice = Binding(
            get: { product },
            set: { value in
                product = value
                download = false
                latestCompatible = false
                selection = items.first { $0.kind.tool == value }?.id
            })
        Picker("Product", selection: choice) {
            ForEach(GuestDeveloperTool.installationOrder) { tool in
                Text(tool.title).tag(Optional(tool))
            }
            Text("Apps, Packages & Files").tag(nil as GuestDeveloperTool?)
        }
        if product == .codex {
            Picker("Source", selection: $download) {
                Text("Installer Library").tag(false)
                Text("Download on Mac").tag(true)
            }
        }
        if !download {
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
                switch item.kind {
                case .xcode: XcodeAgreementNotice()
                case .homebrew, .commandLineTools:
                    Text("Approve installation in Guest if macOS asks.").foregroundStyle(.secondary)
                case .pkg, .manual:
                    Text("Finish in Guest and check the result manually.").foregroundStyle(.secondary)
                default: EmptyView()
                }
            }
        }
    }
}

struct GuestInstallerItem: Codable, Equatable, Identifiable, Sendable {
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
