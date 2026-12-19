import Foundation

enum GuestApplePackageTrust {
    // Apple publishes this SHA-256 fingerprint for the Software Update issuing CA.
    private static let softwareUpdateCA = "1299e9bfe776a29ff452f8c4f5e55f3b4dfd2934349dd1850b8274f35c71745c"

    static func isSoftwareUpdateSignature(_ output: String) -> Bool {
        let lines = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.contains("Status: signed Apple Software"),
            let leaf = lines.firstIndex(of: "1. Software Update"),
            let issuer = lines.firstIndex(of: "2. Apple Software Update Certification Authority"),
            let root = lines.firstIndex(of: "3. Apple Root CA"), leaf < issuer, issuer < root,
            let marker = lines[(issuer + 1)..<root].firstIndex(where: { $0.hasPrefix("SHA256 Fingerprint:") })
        else { return false }
        let start = lines[marker].dropFirst("SHA256 Fingerprint:".count)
        let continuation = lines[(marker + 1)..<root].prefix { !$0.hasPrefix("---") }
        let fingerprintLines = [String(start)] + continuation
        let hex = fingerprintLines.joined().lowercased().filter { !$0.isWhitespace && $0 != ":" }
        return hex == softwareUpdateCA
    }
}
