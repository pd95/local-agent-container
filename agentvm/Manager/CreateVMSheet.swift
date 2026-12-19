import SwiftUI
import UniformTypeIdentifiers

struct CreateVMSheet: View {
    let library: VMLibrary
    let submit: (VMCreation, String?) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var options: VMCreation
    @State private var diskSize: String
    @State private var cpuCount: String
    @State private var memory: String
    @State private var pickerPresented = false
    @State private var pickerError: String?
    @State private var imageInfo: VMRestoreImageInfo?
    @State private var inspectedImage: URL?
    @State private var inspectionError: String?
    @State private var configuresGuest: Bool
    @State private var fullName: String
    @State private var accountName: String
    @State private var remoteLogin: Bool
    @State private var installGuestAutomatically: Bool
    @State private var password = ""
    @State private var confirmation = ""

    init(library: VMLibrary, options: VMCreation, submit: @escaping (VMCreation, String?) throws -> Void) {
        self.library = library
        _options = State(initialValue: options)
        _diskSize = State(initialValue: String(options.diskGiB))
        _cpuCount = State(initialValue: String(options.cpuCount))
        _memory = State(initialValue: String(options.memoryGiB))
        _configuresGuest = State(initialValue: options.guestAccount != nil)
        _fullName = State(initialValue: options.guestAccount?.fullName ?? "")
        _accountName = State(initialValue: options.guestAccount?.username ?? "")
        _remoteLogin = State(initialValue: options.guestAccount?.remoteLogin ?? false)
        _installGuestAutomatically = State(initialValue: options.guestAccount?.installGuestAutomatically == true)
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
                    if let imageInfo, inspectedImage == options.image {
                        LabeledContent("Version", value: imageInfo.title)
                    } else if let inspectionError {
                        Text(inspectionError).foregroundStyle(.secondary)
                    } else if options.image != nil {
                        ProgressView("Checking the restore image…")
                            .controlSize(.small)
                    }
                    VMLatestRestoreImageControls(
                        cache: VMRestoreImageCache(library: library), selectedImage: imageSelection,
                        clearsGuestSetup: configuresGuest && options.image != nil)
                    if let installerPage = Self.installerPage {
                        Link("Download macOS restore images from Apple", destination: installerPage)
                    }
                }
                Section("Virtual Machine") {
                    TextField("Name", text: $options.name, prompt: Text("Automatic"))
                    VMResourceField(title: "Disk Size (GiB)", bounds: VMResourceBounds.diskGiB, text: $diskSize)
                    VMResourceField(title: "CPU Cores", bounds: resourceBounds?.cpuCount, text: $cpuCount)
                    VMResourceField(title: "Memory (GiB)", bounds: resourceBounds?.memoryGiB, text: $memory)
                    Picker("Network on Startup", selection: networkOnStart) {
                        Text("Connected").tag(true)
                        Text("Disconnected").tag(false)
                    }
                }
                guestSetup
            }
            .formStyle(.grouped)
            .frame(minHeight: 380)
            if let pickerError {
                Text(pickerError).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Create VM") {
                    do {
                        let settings = try validatedOptions()
                        try submit(settings, settings.guestAccount == nil ? nil : password)
                        clearPassword()
                        dismiss()
                    } catch {
                        pickerError = error.localizedDescription
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!resourcesAreValid || (configuresGuest && !offersGuestAccount))
            }
        }
        .padding(24)
        .frame(width: 530)
        .task(id: options.image) { await inspectImage(options.image) }
        .fileImporter(
            isPresented: $pickerPresented, allowedContentTypes: [UTType(filenameExtension: "ipsw") ?? .data]
        ) { result in
            switch result {
            case .success(let url):
                selectImage(url)
            case .failure(let error):
                pickerError = error.localizedDescription
            }
        }
    }

    private var imageSelection: Binding<URL?> {
        Binding(get: { options.image }, set: { if let image = $0 { selectImage(image) } })
    }

    private var networkOnStart: Binding<Bool> {
        Binding(get: { options.networkOnStart != false }, set: { options.networkOnStart = $0 })
    }

    private func selectImage(_ url: URL) {
        if url != options.image {
            clearPassword()
            configuresGuest = false
            remoteLogin = false
            installGuestAutomatically = false
            inspectedImage = nil
            imageInfo = nil
            inspectionError = nil
        }
        options.image = url
        pickerError = nil
    }

    private var offersGuestAccount: Bool { inspectedImage == options.image && imageInfo?.offersGuestAccount == true }

    private var resourceBounds: VMResourceBounds? { inspectedImage == options.image ? imageInfo?.resourceBounds : nil }

    private var resourcesAreValid: Bool {
        guard let resources = resourceBounds, let disk = Int(diskSize), let cpu = Int(cpuCount),
            let memory = Int(memory)
        else { return false }
        return VMResourceBounds.diskGiB.contains(disk) && resources.cpuCount.contains(cpu)
            && resources.memoryGiB.contains(memory)
    }

    @ViewBuilder private var guestSetup: some View {
        if offersGuestAccount {
            Section("Guest Setup") {
                Toggle("Create a guest administrator on first startup", isOn: $configuresGuest)
                    .onChange(of: configuresGuest) { _, enabled in
                        if !enabled {
                            clearPassword()
                            remoteLogin = false
                            installGuestAutomatically = false
                        }
                    }
                if configuresGuest {
                    TextField("Full Name", text: $fullName)
                    TextField("Account Name", text: $accountName)
                        .autocorrectionDisabled()
                    SecureField("Password", text: $password)
                    SecureField("Verify Password", text: $confirmation)
                    Text("AgentVM uses this password for guest setup and does not save it.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Toggle("Enable Remote Login (SSH)", isOn: $remoteLogin)
                        .disabled(installGuestAutomatically)
                        .help("An SSH client needs network access to the VM.")
                    Toggle("Install AgentVM-Guest automatically", isOn: $installGuestAutomatically)
                        .disabled(remoteLogin)
                    Text(
                        "Turns on automatic sign-in and opens AgentVM-Guest at login. AgentVM uses temporary SSH "
                            + "on a private network and turns it off before normal networking."
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    if installGuestAutomatically || remoteLogin {
                        Text("You can enable one of these options at a time.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        } else if imageInfo != nil || inspectionError != nil {
            Section("Guest Setup") {
                if configuresGuest {
                    Text("Choose a supported image to use your saved account settings.")
                        .foregroundStyle(.secondary)
                    Button("Use Setup Assistant") { configuresGuest = false }
                } else {
                    Text("Create the administrator in macOS Setup Assistant.")
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func validatedOptions() throws -> VMCreation {
        var settings = options
        settings.diskGiB = Int(diskSize) ?? 0
        settings.cpuCount = Int(cpuCount) ?? 0
        settings.memoryGiB = Int(memory) ?? 0
        _ = try settings.validatedImage()
        guard let resourceBounds else { throw AgentVMError("Wait for the restore image check to finish.") }
        try resourceBounds.validate(cpu: settings.cpuCount, memory: settings.memoryGiB)
        settings.guestAccount = nil
        if configuresGuest {
            guard offersGuestAccount else { throw AgentVMError("Choose a supported macOS 27 or later restore image.") }
            guard password == confirmation else { throw AgentVMError("The passwords do not match.") }
            let account = VMGuestAccount(
                fullName: fullName.trimmingCharacters(in: .whitespacesAndNewlines),
                username: accountName.trimmingCharacters(in: .whitespacesAndNewlines),
                remoteLogin: remoteLogin, installGuestAutomatically: installGuestAutomatically ? true : nil)
            _ = try account.startOptions(password: password)
            settings.guestAccount = account
        }
        return settings
    }

    private func clearPassword() {
        password = ""
        confirmation = ""
    }

    private func inspectImage(_ selection: URL?) async {
        guard let selection else { return }
        do {
            let info = try await VMRestoreImageInfo.load(selection)
            guard !Task.isCancelled, selection == options.image else { return }
            inspectedImage = selection
            imageInfo = info
        } catch {
            guard !Task.isCancelled, selection == options.image else { return }
            inspectionError = error.localizedDescription
        }
    }
}
