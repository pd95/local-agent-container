import Foundation

struct VMRestoreImageSelection {
    struct Request: Identifiable {
        let id = UUID()
        let offer: VMRestoreImageOffer
    }

    private(set) var pending: VMRestoreImageOffer?
    private(set) var request: Request?
    private(set) var activity: VMRestoreImageCache.Activity?
    private(set) var failure: String?

    mutating func select(_ offer: VMRestoreImageOffer) {
        cancel()
        pending = offer
    }

    mutating func begin() {
        guard let pending, request == nil else { return }
        failure = nil
        request = Request(offer: pending)
    }

    mutating func cancel() {
        self = Self()
    }

    func isCurrent(_ work: Request) -> Bool { request?.id == work.id }

    mutating func report(_ update: VMRestoreImageCache.Activity, for work: Request) {
        if isCurrent(work) { activity = update }
    }

    mutating func fail(_ error: any Error, for work: Request) {
        guard isCurrent(work) else { return }
        failure = error.localizedDescription
        request = nil
        activity = nil
    }

    mutating func complete(_ work: Request) -> Bool {
        guard isCurrent(work) else { return false }
        cancel()
        return true
    }
}
