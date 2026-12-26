import Foundation

struct GuestHomebrewSearch: Codable, Equatable, Sendable {
    struct Entry: Codable, Equatable, Identifiable, Sendable {
        let kind: GuestPackageRequest.HomebrewKind
        let name: String
        let version: String?
        let summary: String
        var id: String { request.identity.id }
        var request: GuestPackageRequest { .init(ecosystem: .homebrew, name: name, kind: kind) }

        var isValid: Bool {
            request.isValid && request.identity.name == name && summary.utf8.count <= 360
                && (version.map { $0.utf8.count <= 96 } ?? true)
        }
    }

    let query: String
    let updated: Date?
    let fresh: Bool
    let entries: [Entry]
    let suggestions: Bool

    var exact: [Entry] { entries.filter { $0.name == query } }
    var automaticSelection: Entry? { fresh && exact.count == 1 ? exact.first : nil }

    static func normalized(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func search(_ query: String, in entries: [Entry], updated: Date?, fresh: Bool) -> Self {
        let query = normalized(query)
        var matches: [[Entry]] = [[], [], [], []]
        var suggestions: [Entry] = []
        if !query.isEmpty && query.utf8.count <= 96 {
            for entry in entries {
                if entry.name == query {
                    matches[0].append(entry)
                } else if entry.name.hasPrefix(query) {
                    matches[1].append(entry)
                } else if entry.name.contains(query) {
                    matches[2].append(entry)
                } else if entry.summary.lowercased().contains(query) {
                    matches[3].append(entry)
                } else if suggestions.count < 8, query.utf8.count >= 3, close(entry.name, query) {
                    suggestions.append(entry)
                }
            }
        }
        let results = matches.flatMap { $0 }.prefix(24)
        return .init(
            query: query, updated: updated, fresh: fresh,
            entries: results.isEmpty ? suggestions : Array(results),
            suggestions: results.isEmpty && !suggestions.isEmpty)
    }

    private static func close(_ name: String, _ query: String) -> Bool {
        guard abs(name.utf8.count - query.utf8.count) <= 1 else { return false }
        let first = name.utf8
        let second = query.utf8
        let prefix = zip(first, second).prefix { $0 == $1 }.count
        let a = first.dropFirst(prefix)
        let b = second.dropFirst(prefix)
        if a.count == b.count {
            return a.dropFirst().elementsEqual(b.dropFirst())
                || (a.count >= 2 && a.first == b.dropFirst().first && b.first == a.dropFirst().first
                    && a.dropFirst(2).elementsEqual(b.dropFirst(2)))
        }
        return a.count > b.count ? a.dropFirst().elementsEqual(b) : b.dropFirst().elementsEqual(a)
    }
}
