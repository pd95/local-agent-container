import SwiftUI
import UniformTypeIdentifiers

extension View {
    func fileDropTarget(
        enabled: Bool = true, accept: @escaping (Result<URL, any Error>) -> Void
    ) -> some View {
        modifier(
            FileDropTarget(enabled: enabled, acceptsMultiple: false) { result in
                let single = result.flatMap { urls in
                    urls.first.map(Result.success) ?? .failure(FileDropTarget.DropError.unreadable)
                }
                accept(single)
            })
    }

    func filesDropTarget(
        enabled: Bool = true, accept: @escaping (Result<[URL], any Error>) -> Void
    ) -> some View {
        modifier(FileDropTarget(enabled: enabled, acceptsMultiple: true, accept: accept))
    }
}

struct FileDropTarget: ViewModifier {
    enum DropError: LocalizedError {
        case unreadable, multipleItems

        var errorDescription: String? {
            switch self {
            case .unreadable: "Could not read the dropped file or folder. Choose an item in Finder."
            case .multipleItems: "Drop one item here."
            }
        }
    }

    let enabled: Bool
    let acceptsMultiple: Bool
    let accept: (Result<[URL], any Error>) -> Void

    @Environment(\.isEnabled) private var controlsEnabled
    @State private var isTargeted = false
    @State private var pending: UUID?

    private var canDrop: Bool { enabled && controlsEnabled }

    func body(content: Content) -> some View {
        content
            .contentShape(.rect)
            .background(isTargeted && canDrop ? Color.accentColor.opacity(0.14) : .clear, in: .rect(cornerRadius: 6))
            .onDrop(of: canDrop && pending == nil ? [UTType.fileURL] : [], isTargeted: $isTargeted, perform: drop)
            .onChange(of: canDrop) { _, available in
                if !available { clear() }
            }
            .onDisappear(perform: clear)
    }

    private func drop(_ providers: [NSItemProvider]) -> Bool {
        guard canDrop, pending == nil, !providers.isEmpty else { return false }
        guard acceptsMultiple || providers.count == 1 else {
            accept(.failure(DropError.multipleItems))
            return false
        }
        let id = UUID()
        pending = id
        Self.load(providers) { result in
            guard pending == id else { return }
            pending = nil
            accept(result)
        }
        return true
    }

    static func load(_ providers: [NSItemProvider], completion: @escaping (Result<[URL], any Error>) -> Void) {
        guard !providers.isEmpty else {
            completion(.failure(DropError.unreadable))
            return
        }
        let batch = Batch(count: providers.count, completion: completion)
        for (index, provider) in providers.enumerated() {
            // Start each provider load before SwiftUI's drop callback returns.
            _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
                let url = data.flatMap(localURL)
                Task { @MainActor in batch.receive(url, at: index) }
            }
        }
    }

    nonisolated private static func localURL(_ data: Data) -> URL? {
        guard let text = String(data: data, encoding: .utf8), !text.utf8.contains(0), !text.contains("%00") else {
            return nil
        }
        let literal = unescapedLocalURL(text)
        guard let url = URL(string: text, encodingInvalidCharacters: false), url.fragment() == nil, url.query() == nil
        else { return literal }
        guard url.isFileURL, url.path.hasPrefix("/"), isLocalHost(url.host() ?? "") else { return nil }
        if let literal, literal.path != url.path, FileManager.default.fileExists(atPath: literal.path) {
            return FileManager.default.fileExists(atPath: url.path) ? nil : literal
        }
        return url
    }

    nonisolated private static func unescapedLocalURL(_ text: String) -> URL? {
        // Foundation also supplies unescaped file URL data. Preserve its literal path characters.
        let prefix = "file://"
        guard text.lowercased().hasPrefix(prefix) else { return nil }
        let authorityAndPath = text.dropFirst(prefix.count)
        guard let pathStart = authorityAndPath.firstIndex(of: "/"),
            isLocalHost(String(authorityAndPath[..<pathStart]))
        else { return nil }
        return URL(filePath: String(authorityAndPath[pathStart...]))
    }

    nonisolated private static func isLocalHost(_ host: String) -> Bool {
        host.isEmpty || host.lowercased() == "localhost"
    }

    private func clear() {
        pending = nil
        isTargeted = false
    }

    @MainActor
    private final class Batch {
        private var urls: [URL?]
        private var remaining: Int
        private let completion: (Result<[URL], any Error>) -> Void

        init(count: Int, completion: @escaping (Result<[URL], any Error>) -> Void) {
            urls = Array(repeating: nil, count: count)
            remaining = count
            self.completion = completion
        }

        func receive(_ url: URL?, at index: Int) {
            urls[index] = url
            remaining -= 1
            guard remaining == 0 else { return }
            let files = urls.compactMap { $0 }
            completion(files.count == urls.count ? .success(files) : .failure(DropError.unreadable))
        }
    }
}
