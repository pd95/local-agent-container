import Foundation
import Testing

@testable import AgentVM

struct GuestAdministratorEnrollmentTests {
    @Test func liveRequestsRequireTheCurrentAccountBootAndEntry() throws {
        typealias Offer = GuestAdministratorEnrollmentWire.Offer
        typealias Status = GuestAdministratorVerification.Status
        let guest = GuestPasswordRequestWire.Identity(id: UUID(), boot: UUID(), userID: 501, username: "proof")
        let session = GuestShutdown.Session(guestBoot: guest.boot, user: guest.userID, app: UUID())
        let account = GuestAdministratorVerification.Account(session: session, username: guest.username)
        let boot = UUID()
        let status = Status(boot: boot, account: account, saved: true, generation: UUID())
        var offer = Offer(guest: guest, plan: UUID(), hostBoot: boot, operation: .recheck, status: status)
        let received = try JSONDecoder().decode(Offer.self, from: JSONEncoder().encode(offer))
        #expect(received.isLive)
        offer.status = Status(boot: UUID(), account: account, saved: true, generation: status.generation)
        #expect(!offer.isLive)
        offer.status = Status(boot: boot, account: account, saved: false, generation: nil)
        #expect(!offer.isLive)
        let other = GuestAdministratorVerification.Account(session: session, username: "other")
        offer.status = Status(boot: boot, account: other, saved: true, generation: status.generation)
        #expect(!offer.isLive)
        #expect(!status.matchesEntry(Status(boot: boot, account: account, saved: true, generation: UUID())))
        let reopened = GuestShutdown.Session(guestBoot: guest.boot, user: guest.userID, app: UUID())
        let newAccount = GuestAdministratorVerification.Account(session: reopened, username: guest.username)
        let newStatus = Status(boot: boot, account: newAccount, saved: true, generation: status.generation)
        #expect(!status.matchesEntry(newStatus))
    }

    @Test func onlyAnApprovalCanCarryAChallenge() {
        typealias Reply = GuestAdministratorEnrollmentWire.Reply
        #expect(Reply(status: .approved, challenge: UUID()).isApprovalDecision)
        #expect(!Reply(status: .approved).isApprovalDecision)
        #expect(Reply(status: .denied).isApprovalDecision)
        #expect(Reply(status: .alreadySaved).isApprovalDecision)
        #expect(!Reply(status: .denied, challenge: UUID()).isApprovalDecision)
        #expect(!Reply(status: .saved).isApprovalDecision)
        #expect(Reply(status: .saved).isSubmissionResult)
        #expect(!Reply(status: .saved, challenge: UUID()).isSubmissionResult)
        #expect(!Reply(status: .approved, challenge: UUID()).isSubmissionResult)
    }

    @Test func onlyTheApprovedChallengeCanSubmitABoundedPassword() {
        typealias Submission = GuestAdministratorEnrollmentWire.Submission
        let challenge = UUID()
        let submission = Submission(challenge: challenge, password: "disposable-proof")
        #expect(submission.matches(challenge))
        #expect(!submission.matches(UUID()))
        #expect(!Submission(challenge: challenge, password: "").matches(challenge))
        let oversized = String(repeating: "p", count: 100_000)
        #expect(!Submission(challenge: challenge, password: oversized).matches(challenge))
    }

    @Test func offeringEnrollmentLeavesSetupCompletionAlone() throws {
        var plan = GuestSetupPlan(id: UUID(), bootID: UUID(), steps: [])
        let wasComplete = plan.isComplete
        plan.offersAdministratorEnrollment = true
        let transmitted = try JSONEncoder().encode(plan)
        let received = try JSONDecoder().decode(GuestSetupPlan.self, from: transmitted)
        #expect(received.offersAdministratorEnrollment == true)
        #expect(received.isComplete == wasComplete)
    }
}
