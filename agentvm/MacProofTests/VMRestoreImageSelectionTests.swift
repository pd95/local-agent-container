import Testing

@testable import AgentVM

@MainActor
struct VMRestoreImageSelectionTests {
    @Test func remoteSelectionRequiresConfirmationAndIgnoresCancelledWork() throws {
        let firstOffer = try #require(VMRestoreImageOffer.selectedReleases.first)
        let secondOffer = try #require(VMRestoreImageOffer.selectedReleases.last)
        var selection = VMRestoreImageSelection()
        selection.select(firstOffer)
        #expect(selection.request == nil)
        selection.begin()
        let first = try #require(selection.request)

        selection.cancel()
        #expect(selection.pending == nil)
        selection.select(secondOffer)
        selection.begin()
        let second = try #require(selection.request)
        selection.report(.inspecting, for: first)
        selection.fail(AgentVMError("Late failure"), for: first)
        let acceptedFirst = selection.complete(first)
        #expect(acceptedFirst == false)
        #expect(selection.activity == nil)
        #expect(selection.failure == nil)
        #expect(selection.request?.id == second.id)
        let acceptedSecond = selection.complete(second)
        #expect(acceptedSecond)
        #expect(selection.pending == nil)
    }

    @Test func failedDownloadKeepsTheOfferAvailableForRetry() throws {
        let offer = try #require(VMRestoreImageOffer.selectedReleases.first)
        var selection = VMRestoreImageSelection()
        selection.select(offer)
        selection.begin()
        let request = try #require(selection.request)
        selection.fail(AgentVMError("Transfer failed"), for: request)
        #expect(selection.pending?.build == offer.build)
        #expect(selection.failure == "Transfer failed")
        #expect(selection.request == nil)

        selection.begin()
        #expect(selection.request?.offer.build == offer.build)
        #expect(selection.request?.id != request.id)
        #expect(selection.failure == nil)
    }
}
