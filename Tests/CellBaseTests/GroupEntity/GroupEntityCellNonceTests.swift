// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
import CellBaseTestSupport
@_spi(Testing) @_spi(CellRuntimeRecovery) @testable import CellBase

// An approval counts only with the nonce the group cell issued for that one
// answer: the proposal, the decision and the approver, used once, within
// 120 seconds, and only in the process that issued it.
final class GroupEntityCellNonceTests: GroupEntityCellTestCase {
    /// Sends an approval of `created` by `approver` whose evidence answers
    /// `challenge`.
    private func approve(
        _ created: CreatedProposal,
        in group: GroupEntityCell,
        as approver: Identity,
        answering challenge: Data
    ) async throws -> ValueType? {
        let approval = try await approvalJSON(
            created.proposal, by: approver, .approve,
            evidence: evidence(challenge: challenge, approver: approver))
        return try await group.set(
            keypath: GroupEntityContract.proposalApprove,
            value: decidePayload(created.proposalID, approval),
            requester: approver)
    }

    func testANonceIsUsedOnceEvenWhenTheAnswerWasRefused() async throws {
        let stage = try await makeGroupStage()
        let (group, founder) = (stage.group, stage.founder)
        let verifier = try XCTUnwrap(stage.verifier)
        let ada = try await identity("student:ada")
        let created = try await createProposal(try roleRequest(subject: ada), in: group, as: founder)
        let issued = try await challenge(created.proposalID, .approve, as: founder, in: group)
        XCTAssertEqual(issued.nonce.count, GroupApprovalChallenge.nonceLength)
        let approval = try await approvalJSON(
            created.proposal, by: founder, .approve, evidence: evidence(challenge: issued.challenge, approver: founder))
        let payload = decidePayload(created.proposalID, approval)

        verifier.accepting = false
        await assertGroupError(.refused("fresh_auth_invalid"), "an answer the verifier refuses") {
            try await group.set(keypath: GroupEntityContract.proposalApprove, value: payload, requester: founder)
        }
        XCTAssertEqual(verifier.calls.count, 1)

        // The same answer again, now that the verifier would take it.
        verifier.accepting = true
        await assertGroupError(.refused("fresh_auth_nonce_missing"), "the same answer a second time") {
            try await group.set(keypath: GroupEntityContract.proposalApprove, value: payload, requester: founder)
        }
        XCTAssertEqual(verifier.calls.count, 1, "the replay reached the verifier")
        XCTAssertEqual(group.currentLog.records.first?.approvals, [])

        // A new nonce is a new answer, and it counts.
        let decided = try await decide(created, in: group, as: founder)
        XCTAssertEqual(decided[Proposal.status], .string("signed"))
    }

    func testANonceOlderThanTwoMinutesIsRefused() async throws {
        let stage = try await makeGroupStage()
        let (group, founder) = (stage.group, stage.founder)
        let verifier = try XCTUnwrap(stage.verifier)
        let ada = try await identity("student:ada")
        let created = try await createProposal(try roleRequest(subject: ada), in: group, as: founder)
        XCTAssertEqual(GroupApprovalChallenge.maximumAge, 120)

        let start = clock.now
        let issued = try await challenge(created.proposalID, .approve, as: founder, in: group)
        XCTAssertEqual(issued.expiresAt, IdentityLinkProtocolService.iso8601(start.addingTimeInterval(120)))
        // The passkey answers at once; the answer reaches the cell at 120 s.
        let answer = try await approvalJSON(
            created.proposal, by: founder, .approve,
            evidence: evidence(challenge: issued.challenge, approver: founder, performedAt: start.addingTimeInterval(1)))
        clock.now = start.addingTimeInterval(120)
        await assertGroupError(.refused("fresh_auth_nonce_expired"), "a nonce at 120 s") {
            try await group.set(
                keypath: GroupEntityContract.proposalApprove,
                value: self.decidePayload(created.proposalID, answer), requester: founder)
        }
        // A nonce answered and sent well after it ran out.
        let later = try await challenge(created.proposalID, .approve, as: founder, in: group)
        clock.now = clock.now.addingTimeInterval(121)
        await assertGroupError(.refused("fresh_auth_nonce_expired"), "a nonce at 121 s") {
            try await self.approve(created, in: group, as: founder, answering: later.challenge)
        }
        XCTAssertEqual(verifier.calls.count, 0)
        XCTAssertEqual(group.currentLog.records.first?.status, .pending)

        // Just inside the two minutes it counts.
        let inTime = try await challenge(created.proposalID, .approve, as: founder, in: group)
        clock.now = clock.now.addingTimeInterval(119)
        let decided = try await approve(created, in: group, as: founder, answering: inTime.challenge)
        guard case .object(let object)? = decided else {
            return XCTFail("the approval was not answered: \(String(describing: decided))")
        }
        XCTAssertEqual(object[Proposal.status], .string("signed"))
    }

    func testANonceForAnotherProposalDecisionOrApproverIsRefused() async throws {
        let stage = try await makeGroupStage(founderNames: ["kjetil", "petter"])
        let (group, kjetil, petter) = (stage.group, stage.founders[0], stage.founders[1])
        let verifier = try XCTUnwrap(stage.verifier)
        let ada = try await identity("student:ada")
        let grace = try await identity("student:grace")
        let first = try await createProposal(try roleRequest(subject: ada), in: group, as: kjetil)
        let second = try await createProposal(try roleRequest(subject: grace), in: group, as: kjetil)

        let forSecond = try await challenge(second.proposalID, .approve, as: kjetil, in: group)
        let forReject = try await challenge(first.proposalID, .reject, as: kjetil, in: group)
        let petters = try await challenge(first.proposalID, .approve, as: petter, in: group)
        let wrong: [(String, Data)] = [
            ("a nonce for another proposal", forSecond.challenge),
            ("a nonce for the other decision", forReject.challenge),
            ("a nonce for another owner", petters.challenge),
        ]
        // Nothing is outstanding for this proposal, decision and approver.
        for (what, challenge) in wrong {
            await assertGroupError(.refused("fresh_auth_nonce_missing"), what) {
                try await self.approve(first, in: group, as: kjetil, answering: challenge)
            }
        }
        // With his own outstanding, theirs does not match it, and his own
        // stays in place.
        let own = try await challenge(first.proposalID, .approve, as: kjetil, in: group)
        for (what, challenge) in wrong {
            await assertGroupError(.refused("fresh_auth_challenge_mismatch"), what) {
                try await self.approve(first, in: group, as: kjetil, answering: challenge)
            }
        }
        XCTAssertEqual(verifier.calls.count, 0)
        XCTAssertEqual(group.currentLog.records.map(\.approvals.count), [0, 0])

        let decided = try await approve(first, in: group, as: kjetil, answering: own.challenge)
        guard case .object(let object)? = decided else {
            return XCTFail("the approval was not answered: \(String(describing: decided))")
        }
        XCTAssertEqual(object[Proposal.status], .string("signed"))
        // The nonces issued for the others are still theirs to use.
        let other = try await approve(second, in: group, as: kjetil, answering: forSecond.challenge)
        guard case .object(let otherObject)? = other else {
            return XCTFail("the approval was not answered: \(String(describing: other))")
        }
        XCTAssertEqual(otherObject[Proposal.status], .string("signed"))
    }

    func testANonceFromBeforeARestartIsRefusedAfterIt() async throws {
        var stage = try await makeGroupStage()
        let founder = stage.founder
        let ada = try await identity("student:ada")
        let created = try await createProposal(try roleRequest(subject: ada), in: stage.group, as: founder)
        let issued = try await challenge(created.proposalID, .approve, as: founder, in: stage.group)
        let approval = try await approvalJSON(
            created.proposal, by: founder, .approve, evidence: evidence(challenge: issued.challenge, approver: founder))

        stage = try await restartGroup(stage)
        let readmitted = await admit(founder, to: stage.group)
        XCTAssertEqual(readmitted, .signed)
        let group = stage.group
        await assertGroupError(.refused("fresh_auth_nonce_missing"), "a nonce the process before issued") {
            try await group.set(
                keypath: GroupEntityContract.proposalApprove,
                value: self.decidePayload(created.proposalID, approval), requester: founder)
        }
        XCTAssertEqual(group.currentLog.records.first?.approvals, [])

        let decided = try await decide(created, in: group, as: founder)
        XCTAssertEqual(decided[Proposal.status], .string("signed"))
    }

    func testOnlyAnOwnerIsIssuedANonce() async throws {
        let stage = try await makeGroupStage()
        let (group, founder) = (stage.group, stage.founder)
        let ada = try await identity("student:ada")
        let stranger = try await identity("stranger")
        let created = try await createProposal(try roleRequest(subject: ada), in: group, as: founder)
        let payload = ValueType.object([
            Proposal.proposalID: .string(created.proposalID), Proposal.decision: .string("approve"),
        ])
        for (who, requester) in [("a stranger", stranger), ("the node owner", stage.nodeOwner), ("the cell owner", stage.cellOwner)] {
            await assertDenied("a nonce for \(who)") {
                try await group.set(keypath: GroupEntityContract.proposalChallenge, value: payload, requester: requester)
            }
        }
        await assertGroupError(.invalidPayload("decision_unknown"), "a decision that is neither") {
            try await group.set(
                keypath: GroupEntityContract.proposalChallenge,
                value: .object([Proposal.proposalID: .string(created.proposalID), Proposal.decision: .string("abstain")]),
                requester: founder)
        }
        await assertGroupError(.refused("proposal_unknown"), "a proposal the group does not have") {
            try await group.set(
                keypath: GroupEntityContract.proposalChallenge,
                value: .object([Proposal.proposalID: .string("nope"), Proposal.decision: .string("approve")]),
                requester: founder)
        }
        _ = try await decide(created, in: group, as: founder)
        await assertGroupError(.refused("proposal_not_pending"), "a nonce for a decided proposal") {
            try await group.set(keypath: GroupEntityContract.proposalChallenge, value: payload, requester: founder)
        }
    }
}
