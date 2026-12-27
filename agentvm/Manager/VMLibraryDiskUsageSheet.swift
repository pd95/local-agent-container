import SwiftUI

struct VMLibraryDiskUsageSheet: View {
    let library: VMLibrary
    let vmDisks: Set<VMDiskUsage.Target>?
    let baseDisks: Set<VMDiskUsage.Target>?

    @Environment(\.dismiss) private var dismiss
    @State private var files: [VMDiskUsage.Target: VMDiskUsage.File]?

    var body: some View {
        let targets = (vmDisks ?? []).union(baseDisks ?? [])
        VStack(alignment: .leading, spacing: 16) {
            Text("Disk Usage").font(.title2.bold())
            if let files {
                let catalogComplete = vmDisks != nil && baseDisks != nil
                let total = VMDiskUsage.summarize(targets, from: files, catalogComplete: catalogComplete)
                let totalTitle: LocalizedStringKey =
                    catalogComplete && total.measured == total.count ? "Measured total" : "Measured subtotal"
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                    row("VM disks", summary: vmDisks.map { VMDiskUsage.summarize($0, from: files) })
                    row("Base revision disks", summary: baseDisks.map { VMDiskUsage.summarize($0, from: files) })
                    Divider().gridCellUnsizedAxes(.horizontal)
                    row(totalTitle, summary: total)
                }
                Text(
                    "Includes saved VM and base revision disk images. Shared APFS blocks can be counted more than once."
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            } else {
                VMInlineProgress("Measuring disk images…")
            }
            Button("Done") { dismiss() }
                .keyboardShortcut(.defaultAction)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(24)
        .frame(width: 390)
        .task(id: targets) {
            files = nil
            let result = await VMDiskUsage.measure(targets, in: library)
            guard !Task.isCancelled else { return }
            files = result
        }
    }

    private func row(_ title: LocalizedStringKey, summary: VMDiskUsage.Summary?) -> some View {
        GridRow(alignment: .firstTextBaseline) {
            Text(title)
            VStack(alignment: .trailing, spacing: 2) {
                if let bytes = summary?.bytes {
                    Text(bytes.formatted(.byteCount(style: .file)))
                } else {
                    Text("Unavailable").foregroundStyle(.secondary)
                }
                if let summary, summary.measured < summary.count {
                    Text("\(summary.measured) of \(summary.count) measured")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if summary == nil {
                    Text("Catalog could not be read")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .accessibilityElement(children: .combine)
        }
    }
}
