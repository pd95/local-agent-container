import Foundation
import Testing

@testable import AgentVM

struct GuestAdministratorEnrollmentTests {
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
