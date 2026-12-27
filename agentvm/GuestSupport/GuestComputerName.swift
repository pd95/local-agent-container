import Foundation

struct GuestComputerName: Codable, Equatable, Sendable {
    let computer: String
    let local: String

    init(vm: UUID, name: String) {
        computer = name
        let suffix = vm.uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        let stem = name.lowercased().utf8.split { byte in
            !(97...122).contains(byte) && !(48...57).contains(byte)
        }.map { String(decoding: $0, as: UTF8.self) }.joined(separator: "-")
        let prefix = String(stem.prefix(62 - suffix.count)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        local = (prefix.isEmpty ? "vm" : prefix) + "-" + suffix
    }

    var isValid: Bool {
        Self.validComputer(computer) && Self.validLocal(local)
    }

    static func validComputer(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 80
            && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    static func validLocal(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 63 && value.first != "-" && value.last != "-"
            && value.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
    }

    struct Reading: Codable, Equatable, Sendable {
        var computer: String?
        var local: String?
        var attempted: GuestComputerName?
        var rejected: Bool?

        var isValid: Bool {
            if let computer, computer.utf8.count > 255 { return false }
            if computer?.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) == true {
                return false
            }
            return (local.map { GuestComputerName.validLocal($0.lowercased()) } ?? true)
                && (attempted?.isValid ?? true)
        }

        func matches(_ target: GuestComputerName) -> Bool {
            computer == target.computer && local?.lowercased() == target.local
        }

        func guidance(for target: GuestComputerName) -> String? {
            guard attempted == target, !matches(target) else { return nil }
            let message = rejected == true ? "macOS did not apply the requested names." : "Names not yet verified."
            return message + " Choose Apply Names… in AgentVM-Guest or check About and Sharing in guest Settings. "
                + "Expected: \(target.computer) · \(target.local)."
        }
    }
}
