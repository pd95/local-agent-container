import SwiftUI

struct GuestDeveloperDownloadsView: View {
    let tool: GuestDeveloperTool
    let goBack: () -> Void

    @State private var choices: [GuestXcodeReleases.Choice] = []
    @State private var loading = true
    @State private var problem: String?
    @State private var reload = 0

    let guest: GuestMacOSVersion

    init(
        tool: GuestDeveloperTool, guest: GuestMacOSVersion = .init(ProcessInfo.processInfo.operatingSystemVersion),
        goBack: @escaping () -> Void
    ) {
        self.tool = tool
        self.guest = guest
        self.goBack = goBack
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("\(tool.title) Downloads").font(.title2.bold())
            Text("This VM runs macOS \(guest.major).\(guest.minor).\(guest.patch).")
                .foregroundStyle(.secondary)
            if loading {
                ProgressView("Loading compatible releases…")
            } else if let problem {
                Text(problem)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Check Again") { reload += 1 }
            } else if choices.isEmpty {
                Text("No compatible releases were found in the list.").foregroundStyle(.secondary)
            } else if tool == .commandLineTools, let choice = choices.first {
                Link(
                    "Find Command Line Tools for Xcode \(choice.version)",
                    destination: GuestXcodeReleases.appleSearch(for: tool, version: choice.version))
                Text("Check the package requirements on Apple Downloads before installing.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(choices.prefix(6)) { choice in release(choice) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 260)
            }
            Link("Open Apple Downloads", destination: GuestXcodeReleases.appleSearch(for: tool))
            Text("The release list comes from Xcode Releases. Downloads open on Apple’s website.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Back to Installer", action: goBack)
                    .keyboardShortcut(.cancelAction)
            }
        }
        .task(id: reload) { await load() }
    }

    private func release(_ choice: GuestXcodeReleases.Choice) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Xcode \(choice.version) (\(choice.build))").font(.headline)
            Text(choice.supportedMacOS).font(.callout).foregroundStyle(.secondary)
            if choice.downloads.isEmpty {
                let url = GuestXcodeReleases.appleSearch(for: .xcode, version: choice.version)
                Link("Find on Apple Downloads", destination: url)
                    .accessibilityLabel("Find Xcode \(choice.version) on Apple Downloads")
            } else {
                HStack(spacing: 12) {
                    ForEach(choice.downloads) { download in
                        let format = download.url.pathExtension
                        Link("Download .\(format)", destination: download.url)
                            .accessibilityLabel("Download Xcode \(choice.version) .\(format) from Apple")
                    }
                }
            }
        }
    }

    private func load() async {
        loading = true
        problem = nil
        defer { loading = false }
        do {
            choices = try await GuestXcodeReleases.fetch(for: guest)
        } catch {
            if !Task.isCancelled {
                problem = "Couldn’t load Xcode releases. Check this VM’s network or choose a local installer."
            }
        }
    }
}
