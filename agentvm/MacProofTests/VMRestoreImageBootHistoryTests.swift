import Foundation
import Testing

@testable import AgentVM

@MainActor
struct VMRestoreImageBootHistoryTests {
    @Test func keepsTheNewestReceiptForEachExactVersionAndBuild() throws {
        let domain = "local.agentctl.AgentVM.BootHistoryTests.\(UUID().uuidString)"
        let history = VMRestoreImageBootHistory(domain: domain)
        defer { removePreferences(domain) }
        let sonoma = VMRestoreImageCatalogFixture.sonoma
        let goldenGate = VMRestoreImageCatalogFixture.goldenGate
        let sonomaKey = VMRestoreImageCatalog.Key(sonoma.version, build: sonoma.build)
        let goldenGateKey = VMRestoreImageCatalog.Key(goldenGate.version, build: goldenGate.build)
        let other = VMRestoreImageCatalog.Key(sonoma.version, build: goldenGate.build)
        let older = receipt(for: sonomaKey, time: 10, hostBuild: "26B131")
        let newer = receipt(for: sonomaKey, time: 20, hostBuild: "26C62")
        let second = receipt(for: goldenGateKey, time: 30, hostBuild: "26C62")

        #expect(history.receipts().isEmpty)
        try history.record(newer)
        try history.record(second)
        try history.record(older)
        let loaded = VMRestoreImageBootHistory(domain: domain).receipts()
        #expect(loaded == [sonomaKey: newer, goldenGateKey: second])
        #expect(loaded[other] == nil)
    }

    @Test func onlyAddsTheBootLabelToExactRowsWithoutChangingAvailability() throws {
        let sonoma = VMRestoreImageCatalogFixture.sonoma
        let goldenGate = VMRestoreImageCatalogFixture.goldenGate
        let sonomaKey = VMRestoreImageCatalog.Key(sonoma.version, build: sonoma.build)
        let goldenGateKey = VMRestoreImageCatalog.Key(goldenGate.version, build: goldenGate.build)
        let earlierHost = receipt(for: sonomaKey, time: 100, hostBuild: "26B131")
        let mismatched = receipt(for: goldenGateKey, time: 100, hostBuild: "26C62")
        let rows = VMRestoreImageCatalog.rows(
            cached: [], offers: [sonoma, goldenGate], latest: goldenGate,
            bootHistory: [sonomaKey: earlierHost, goldenGateKey: earlierHost])

        let booted = try #require(rows.first { $0.id == sonomaKey })
        #expect(booted.boot == earlierHost)
        #expect(booted.boot?.detail.contains("26B131") == true)
        #expect(booted.offer?.url == sonoma.url)
        #expect(booted.local == nil)

        let unmarked = try #require(rows.first { $0.id == goldenGateKey })
        #expect(unmarked.boot == nil)
        #expect(unmarked.offer?.url == goldenGate.url)
        #expect(unmarked.isLatest)

        let unknown = VMRestoreImageCatalog.rows(
            cached: [], offers: [], latest: nil, bootHistory: [goldenGateKey: mismatched])
        #expect(unknown.isEmpty)
    }

    private func receipt(for key: VMRestoreImageCatalog.Key, time: TimeInterval, hostBuild: String)
        -> VMRestoreImageBootHistory.Receipt
    {
        .init(
            image: key, host: .init(model: "Mac17,7", chip: "Apple M5 Max", build: hostBuild, version: "27.3.0"),
            observedAt: Date(timeIntervalSinceReferenceDate: time))
    }

    private func removePreferences(_ domain: String) {
        let domain = domain as CFString
        let keys = CFPreferencesCopyKeyList(domain, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
        CFPreferencesSetMultiple(nil, keys, domain, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
        _ = CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
    }
}
