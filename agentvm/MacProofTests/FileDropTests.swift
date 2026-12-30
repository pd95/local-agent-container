import AppKit
import Foundation
import Testing
import UniformTypeIdentifiers

@testable import AgentVM

@MainActor
struct FileDropTests {
    @Test func consoleAcceptsOnlyOneLocalFolder() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "File")
        try Data().write(to: file)
        let package = folder.appending(path: "Inert.app")
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: false)
        func item(_ url: URL) -> NSPasteboardItem {
            let item = NSPasteboardItem()
            item.setData(url.dataRepresentation, forType: .fileURL)
            return item
        }
        let directory = item(folder)
        #expect(VMConsoleDisplayView.folder(from: [directory]) == VMSharedFolder.physicalDirectory(folder))
        #expect(VMConsoleDisplayView.folder(from: [directory, item(file)]) == nil)
        #expect(VMConsoleDisplayView.folder(from: [item(file)]) == nil)
        #expect(VMConsoleDisplayView.folder(from: [item(package)]) == nil)
        #expect(VMConsoleDisplayView.folder(from: [NSPasteboardItem()]) == nil)
        let remote = try #require(URL(string: "file://example.com/tmp"))
        #expect(VMConsoleDisplayView.folder(from: [item(remote)]) == nil)
    }

    @Test func resolvesFinderFileAndFolderURLsInSelectionOrder() async throws {
        let file = URL(filePath: "/tmp/Localized File %20 © #1?.xip")
        let folder = URL(filePath: "/tmp/Local Folder", directoryHint: .isDirectory)
        let urls = try await load([provider(file), provider(file, encoded: true), provider(folder)]).get()
        #expect(urls.map { $0.standardizedFileURL.path } == [file.path, file.path, folder.path])
    }

    @Test(arguments: ["https://example.com/installer.xip", "file://example.com/tmp/installer.xip", "file:///tmp/A%00"])
    func rejectsTheWholeDropIfAnyProviderHasANonlocalURL(_ nonlocalURL: String) async throws {
        let file = URL(filePath: "/tmp/extra.txt")
        let nonlocal = try #require(URL(string: nonlocalURL))
        let result = await load([provider(file), provider(nonlocal)])
        #expect(throws: FileDropTarget.DropError.unreadable) { try result.get() }
    }

    @Test func rejectsAnAmbiguousLiteralPercentSequence() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let literal = folder.appending(path: "Archive%20.xip")
        let decoded = folder.appending(path: "Archive .xip")
        try Data().write(to: literal)
        try Data().write(to: decoded)
        let raw = Data("file://\(literal.path)".utf8)
        let result = await load([provider(raw)])
        #expect(throws: FileDropTarget.DropError.unreadable) { try result.get() }
        try FileManager.default.removeItem(at: decoded)
        let resolved = try await load([provider(raw)]).get()
        #expect(resolved.map(\.path) == [literal.path])
    }

    private func load(_ providers: [NSItemProvider]) async -> Result<[URL], any Error> {
        await withCheckedContinuation { continuation in
            FileDropTarget.load(providers) { continuation.resume(returning: $0) }
        }
    }

    private func provider(_ url: URL, encoded: Bool = false) -> NSItemProvider {
        provider(encoded ? Data(url.absoluteString.utf8) : url.dataRepresentation)
    }

    private func provider(_ data: Data) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier, visibility: .all) {
            completion in
            completion(data, nil)
            return nil
        }
        return provider
    }
}
