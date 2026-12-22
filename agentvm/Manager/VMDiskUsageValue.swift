import SwiftUI

struct VMDiskUsageValue: View {
    let library: VMLibrary
    let target: VMDiskUsage.Target
    var bootID: UUID?

    @State private var bytes: Int64?
    @State private var measured = false

    var body: some View {
        Group {
            if let bytes {
                Text(bytes.formatted(.byteCount(style: .file)))
            } else if measured {
                Text("Unavailable").foregroundStyle(.secondary)
            } else {
                Text("Measuring…").foregroundStyle(.secondary)
            }
        }
        .help("Space allocated to this disk image on the Mac. A VM created from a base shows its own disk file.")
        .task(id: bootID) {
            let files = await VMDiskUsage.measure([target], in: library)
            guard !Task.isCancelled else { return }
            bytes = files[target]?.bytes
            measured = true
        }
    }
}
