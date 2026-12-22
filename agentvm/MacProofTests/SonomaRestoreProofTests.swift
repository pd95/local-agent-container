import Testing

@MainActor
@Suite(.enabled(if: MacOSRestoreProof.isEnabled("sonoma"), "Run the AgentVM Sonoma Restore Proof scheme."))
struct SonomaRestoreProofTests {
    @Test func downloadsSonoma() async throws {
        try await MacOSRestoreProof(release: .sonoma).download()
    }

    @Test func restoresAndBootsSonoma() async throws {
        try await MacOSRestoreProof(release: .sonoma).boot(restoringIfNeeded: true)
    }

}
