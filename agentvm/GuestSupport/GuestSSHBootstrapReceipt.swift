import Foundation

struct GuestSSHBootstrapRequest: Codable, Equatable, Sendable {
    static let shareName = "AgentVM SSH Proof"
    static let requestFilename = "request.json"
    static let installFilename = "installed.json"
    static let receiptFilename = "retired.json"

    let vmID: UUID
    let bootID: UUID
    let nonce: UUID
    let username: String

    static func supportsUsername(_ username: String) -> Bool {
        let bytes = username.utf8
        guard let first = bytes.first, (97...122).contains(first), bytes.count <= 32 else { return false }
        return bytes.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }
    }
}

struct GuestSSHBootstrapReceipt: Codable, Equatable, Sendable {
    let request: GuestSSHBootstrapRequest
    let kernelBootID: UUID
    let installed: Bool
    let remoteLoginOff: Bool
}
