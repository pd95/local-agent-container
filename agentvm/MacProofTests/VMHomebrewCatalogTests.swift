import Foundation
import Testing

@testable import AgentVM

struct VMHomebrewCatalogTests {
    private let entries: [GuestHomebrewSearch.Entry] = [
        .init(kind: .formula, name: "jq", version: "1.8.1", summary: "JSON processor"),
        .init(kind: .formula, name: "demo", version: "1", summary: "Example"),
        .init(kind: .cask, name: "demo", version: "2", summary: "App"),
        .init(kind: .cask, name: "chatgpt", version: "3", summary: "ChatGPT desktop"),
    ]

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENTVM_ASSISTED_PROOF"] == "console-free"))
    func searchesOfficialHomebrewCatalogWithoutHostBrew() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = VMLibrary(root: root)
        try library.prepare()
        let catalog = VMHomebrewCatalog(library: library)
        let search = await catalog.search("chatgpt", refresh: true)
        let selected = try #require(search.automaticSelection)
        try #require(selected.kind == .cask && selected.version != nil)
        try catalog.validate(selected.request)
        let second = await catalog.search("jq", refresh: false)
        try #require(second.automaticSelection?.kind == .formula && second.updated == search.updated)
        try #require(try catalog.read().entries.count > 1000)
    }

    @Test func selectsOnlyUniqueExactMatchesAndSuggestsWithoutSubstitution() throws {
        let snapshot = VMHomebrewCatalog.Snapshot(updated: Date(), entries: entries)
        #expect(snapshot.search(" ChatGPT ").automaticSelection?.kind == .cask)
        #expect(snapshot.search("DEMO").exact.count == 2)
        #expect(snapshot.search("demo").automaticSelection == nil)
        #expect(snapshot.search("json").entries.first?.name == "jq")
        #expect(snapshot.search("json").automaticSelection == nil)
        let typo = snapshot.search("chatgptt")
        #expect(typo.suggestions && typo.entries.first?.name == "chatgpt")
        #expect(typo.automaticSelection == nil)
        let stale = VMHomebrewCatalog.Snapshot(updated: .distantPast, entries: entries)
        #expect(stale.search("jq").automaticSelection == nil)
    }

    @Test func requiresBothOfficialSourcesAndAnExactFreshSelection() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = VMLibrary(root: root)
        try library.prepare()
        let catalog = VMHomebrewCatalog(library: library)
        let request = GuestPackageRequest(ecosystem: .homebrew, name: "chatgpt", kind: .cask)
        #expect(throws: AgentVMError.self) { try catalog.validate(request) }
        try catalog.publish(.init(updated: .distantPast, entries: entries))
        #expect(throws: AgentVMError.self) { try catalog.validate(request) }
        try catalog.publish(.init(updated: Date(), entries: entries))
        try catalog.validate(request)
        #expect(throws: AgentVMError.self) {
            try catalog.validate(.init(ecosystem: .homebrew, name: "chatgpt"))
        }
        let formula = Data(#"[{"name":"jq","tap":"homebrew/core","versions":{"stable":"1.8.1"}}]"#.utf8)
        let cask = Data(#"[{"token":"chatgpt","name":["ChatGPT"],"tap":"homebrew/cask","version":"3"}]"#.utf8)
        #expect(try VMHomebrewCatalog.entries(formula, kind: .formula).first?.name == "jq")
        #expect(try VMHomebrewCatalog.entries(cask, kind: .cask).first?.name == "chatgpt")
        let long = String(repeating: "1", count: 97)
        let oversized = Data(#"[{"token":"jq","name":["Test"],"tap":"homebrew/cask","version":"\#(long)"}]"#.utf8)
        let retained = try VMHomebrewCatalog.entries(oversized, kind: .cask)
        #expect(retained.first?.name == "jq" && retained.first?.version == nil)
        #expect(throws: AgentVMError.self) {
            try VMHomebrewCatalog.entries(Data("[]".utf8), kind: .cask)
        }
        #expect(throws: AgentVMError.self) {
            let other = Data(#"[{"name":"jq","tap":"other/tap","versions":{}}]"#.utf8)
            _ = try VMHomebrewCatalog.entries(other, kind: .formula)
        }
    }
}
