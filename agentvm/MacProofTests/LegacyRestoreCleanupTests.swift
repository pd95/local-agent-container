import Testing

@MainActor
@Suite(.enabled(if: MacOSRestoreProof.isEnabled("legacy-cleanup"), "Run the AgentVM Legacy Restore Cleanup scheme."))
struct LegacyRestoreCleanupTests {
    @Test func discardsVentura() throws {
        try MacOSRestoreProof(release: .ventura).discard()
    }

    @Test func discardsMonterey() throws {
        try MacOSRestoreProof(release: .monterey).discard()
    }
}
