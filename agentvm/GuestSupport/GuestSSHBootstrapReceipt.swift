import Foundation

struct GuestSSHBootstrapRequest: Codable, Equatable, Sendable {
    static let shareName = "AgentVM SSH Proof"
    static let username = "agentvmbootstrap"
    static let requestFilename = "request.json"
    static let installFilename = "installed.json"
    static let receiptFilename = "retired.json"

    let vmID: UUID
    let bootID: UUID
    let nonce: UUID
}

struct GuestSSHBootstrapReceipt: Codable, Equatable, Sendable {
    let request: GuestSSHBootstrapRequest
    let kernelBootID: UUID
    let installed: Bool
    let remoteLoginOff: Bool
}
