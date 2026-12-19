import Testing

@MainActor
struct CachedRestoreProofTests {
    @Test(.enabled(if: MacOSRestoreProof.isEnabled("cached-restore"), "Run the AgentVM Cached Restore Proof scheme."))
    func preparesNextCachedImage() async throws {
        try await MacOSRestoreProof.prepareNextCachedImage()
    }

    @Test(.enabled(if: MacOSRestoreProof.isEnabled("cached-boot"), "Run the AgentVM Cached Boot Proof scheme."))
    func bootsPreparedCachedImage() async throws {
        try await MacOSRestoreProof.bootPreparedCachedImage()
    }

    @Test(.enabled(if: MacOSRestoreProof.isEnabled("cached-cleanup"), "Run the AgentVM Cached Restore Cleanup scheme."))
    func discardsPreparedCachedImage() throws {
        try MacOSRestoreProof.discardPreparedCachedImage()
    }
}
