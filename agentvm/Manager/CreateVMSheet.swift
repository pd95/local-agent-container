import SwiftUI
import UniformTypeIdentifiers

struct CreateVMSheet: View {
    let submit: (VMCreation) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var options: VMCreation
    @State private var diskSize: String
    @State private var cpuCount: String
    @State private var memory: String
    @State private var pickerPresented = false
    @State private var pickerError: String?

    init(options: VMCreation, submit: @escaping (VMCreation) throws -> Void) {
        _options = State(initialValue: options)
        _diskSize = State(initialValue: String(options.diskGiB))
        _cpuCount = State(initialValue: String(options.cpuCount))
        _memory = State(initialValue: String(options.memoryGiB))
        self.submit = submit
    }

    private static let installerPage = URL(string: "https://developer.apple.com/download/os/")

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Create VM").font(.title2.bold())
            Form {
                Section("macOS Restore Image") {
                    LabeledContent("Restore Image") {
                        HStack {
                            if let image = options.image {
                                Text(image.lastPathComponent)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help(image.path)
                            }
                            Button(options.image == nil ? "Choose Restore Image…" : "Change…") {
                                pickerPresented = true
                            }
                            .help("Select a local .ipsw file.")
                        }
                    }
                    if let installerPage = Self.installerPage {
                        Link("Download macOS restore images from Apple", destination: installerPage)
                    }
                }
                Section("Virtual Machine") {
                    TextField("Name", text: $options.name, prompt: Text("Automatic"))
                    TextField("Disk Size (GiB)", text: $diskSize)
                    TextField("CPU Cores", text: $cpuCount)
                    TextField("Memory (GiB)", text: $memory)
                }
            }
            .formStyle(.grouped)
            if let pickerError {
                Text(pickerError).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Create VM") {
                    do {
                        try submit(validatedOptions())
                        dismiss()
                    } catch {
                        pickerError = error.localizedDescription
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(options.image == nil)
            }
        }
        .padding(24)
        .frame(width: 510)
        .fileImporter(
            isPresented: $pickerPresented, allowedContentTypes: [UTType(filenameExtension: "ipsw") ?? .data]
        ) { result in
            switch result {
            case .success(let url):
                options.image = url
                pickerError = nil
            case .failure(let error):
                pickerError = error.localizedDescription
            }
        }
    }

    private func validatedOptions() throws -> VMCreation {
        var settings = options
        settings.diskGiB = Int(diskSize) ?? 0
        settings.cpuCount = Int(cpuCount) ?? 0
        settings.memoryGiB = Int(memory) ?? 0
        _ = try settings.validatedImage()
        return settings
    }
}
