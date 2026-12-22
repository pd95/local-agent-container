import Testing

@MainActor
@Suite(.enabled(if: MacOSRestoreProof.isEnabled("legacy"), "Run the AgentVM Legacy Restore Proof scheme."))
struct LegacyRestoreProofTests {
    @Test func downloadsVentura() async throws {
        try await MacOSRestoreProof(release: .ventura).download()
    }

    @Test func restoresVentura() async throws {
        try await MacOSRestoreProof(release: .ventura).restore()
    }

    @Test func bootsVentura() async throws {
        try await MacOSRestoreProof(release: .ventura).boot()
    }

    @Test func downloadsMonterey() async throws {
        try await MacOSRestoreProof(release: .monterey).download()
    }

    @Test func restoresMonterey() async throws {
        try await MacOSRestoreProof(release: .monterey).restore()
    }

    @Test func bootsMonterey() async throws {
        try await MacOSRestoreProof(release: .monterey).boot()
    }

}
