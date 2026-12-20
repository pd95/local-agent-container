import Foundation

enum GuestCodexPreferences {
    private static let keys: Set<String> = [
        "model", "model_reasoning_effort", "model_reasoning_summary", "model_verbosity", "personality",
        "hide_agent_reasoning", "show_raw_agent_reasoning", "check_for_update_on_startup",
    ]

    static func select(from config: String) -> [String: String] {
        guard let assignments = rootAssignments(in: config) else { return [:] }
        return assignments.filter { keys.contains($0.key) && isPortableValue($0.value) }
    }

    static func adding(_ preferences: [String: String], to config: String) -> String {
        guard let current = rootAssignments(in: config) else { return config }
        let additions = preferences.keys.sorted().compactMap { key -> String? in
            guard keys.contains(key), current[key] == nil, let value = preferences[key], isPortableValue(value)
            else { return nil }
            return "\(key) = \(value)\n"
        }
        return additions.joined() + config
    }

    private static func isPortableValue(_ value: String) -> Bool {
        value == "true" || value == "false"
            || value.range(of: #"^("[a-zA-Z0-9._-]{1,100}"|'[a-zA-Z0-9._-]{1,100}')$"#, options: .regularExpression)
                != nil
    }

    private static func rootAssignments(in text: String) -> [String: String]? {
        var result: [String: String] = [:]
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("[") { break }
            let assignment = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard assignment.count == 2,
                assignment[0].range(of: #"^[a-zA-Z0-9_-]+(?:\.[a-zA-Z0-9_-]+)*$"#, options: .regularExpression) != nil,
                !assignment[1].contains("\"\"\""), !assignment[1].contains("'''"),
                result[assignment[0]] == nil
            else { return nil }
            let value = assignment[1].split(separator: "#", maxSplits: 1).first.map(String.init) ?? ""
            result[assignment[0]] = value.trimmingCharacters(in: .whitespaces)
        }
        return result
    }
}
