import SwiftUI

struct VMInstallerStorageSheet: View {
    let catalog: VMInstallerLibrary
    @Environment(\.dismiss) private var dismiss
    @State private var inventory: VMInstallerLibrary.Storage?
    @State private var problem: String?
    @State private var busy = false
    @State private var preview: Preview?

    private struct Preview: Identifiable {
        let product: VMInstallerLibrary.Storage.Product
        let inventory: VMInstallerLibrary.Storage
        let count: Int
        var id: String { product.id }
        var candidates: [VMInstallerLibrary.Storage.Version] { product.candidates(keeping: count) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Installer Storage").font(.title2.bold())
            if let inventory {
                Text("Installer file size · \(size(inventory.bytes))")
                Text("Actual space freed depends on shared storage. Manual and unknown files are kept.")
                    .foregroundStyle(.secondary)
                List(inventory.products) { product in
                    DisclosureGroup("\(product.id) · \(size(product.bytes))") {
                        ForEach(product.versions) { version in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(version.item.label)
                                    Text(([version.origin] + version.protection).joined(separator: " · "))
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button(version.pinned ? "Unpin" : "Pin") {
                                    Task { await update { try catalog.setPin(version.id, pinned: !version.pinned) } }
                                }
                            }
                        }
                        if product.versions.contains(where: { $0.offer != nil }) {
                            retention(product, inventory: inventory)
                        }
                    }
                }
                .frame(height: 320)
            }
            if let problem { Text(problem).foregroundStyle(.red) }
            HStack {
                Button("Refresh") { Task { await update {} } }
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button("Close") { dismiss() }
            }
        }
        .padding(24)
        .frame(width: 650)
        .disabled(busy)
        .task { await update {} }
        .sheet(item: $preview) { selection in
            previewSheet(selection)
        }
    }

    @ViewBuilder private func retention(
        _ product: VMInstallerLibrary.Storage.Product, inventory: VMInstallerLibrary.Storage
    ) -> some View {
        let count = inventory.policy.keep[product.id]
        HStack {
            Text(count.map { "Keep newest \($0) automatically" } ?? "Keep All")
            Spacer()
            if count != nil {
                Button("Keep All") { Task { await update { try catalog.keepAll(product.id) } } }
            }
            Menu("Review Cleanup…") {
                ForEach([1, 2, 3, 5, 10], id: \.self) { limit in
                    Button("Keep newest \(limit)") {
                        preview = Preview(product: product, inventory: inventory, count: limit)
                    }
                }
            }
        }
    }

    private func previewSheet(_ selection: Preview) -> some View {
        let candidates = selection.candidates
        let bytes = candidates.reduce(Int64(0)) { $0 + $1.item.bytes }
        return VStack(alignment: .leading, spacing: 12) {
            Text("Keep newest \(selection.count) · \(selection.product.id)").font(.title2.bold())
            Text("Estimated space freed is unknown. Selected files total \(size(bytes)).")
            List {
                Section("Remove") {
                    if candidates.isEmpty { Text("No removable versions.") }
                    ForEach(candidates) { version in Text(version.item.label) }
                }
                Section("Keep") {
                    ForEach(selection.product.versions.filter { !candidates.contains($0) }) { version in
                        let reason = version.pinned ? "Pinned" : version.protection.first ?? version.origin
                        Text("\(version.item.label) · \(reason)")
                    }
                }
            }
            Text("Automatic cleanup runs after a new managed download. Pinned and in-use versions are kept.")
                .foregroundStyle(.secondary)
            HStack {
                Button("Cancel") { preview = nil }
                Spacer()
                Button("Remove Now") { apply(selection, automatic: false) }.disabled(candidates.isEmpty)
                Button("Enable Automatic Cleanup") { apply(selection, automatic: true) }
            }
        }
        .padding(24)
        .frame(width: 610, height: 460)
    }

    private func apply(_ selection: Preview, automatic: Bool) {
        preview = nil
        Task {
            await update {
                try catalog.applyRetention(
                    preview: selection.inventory, product: selection.product.id, keeping: selection.count,
                    automatic: automatic)
            }
        }
    }

    private func update(_ change: @escaping @Sendable () throws -> Void) async {
        busy = true
        defer { busy = false }
        do {
            inventory = try await Task.detached(priority: .utility) {
                try change()
                return try catalog.storage()
            }.value
            problem = nil
        } catch {
            problem = error.localizedDescription
            inventory = try? await Task.detached(priority: .utility) { try catalog.storage() }.value
        }
    }

    private func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
