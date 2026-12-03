// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
import CellBaseTestSupport
@_spi(Testing) @_spi(CellRuntimeRecovery) @testable import CellBase

// Decisions that arrive at the same time (design §10, G1 and G5). The group
// cell takes one mutation at a time through its `GroupMutationGate`; the
// verifier here waits inside the gate on every answer, so calls that are not
// kept apart would overlap there.
//   two owners, one role (G1)                testTwoOwnersApprovingOneRoleAtOnceHaveItSignedOnce
//   two owners, one amendment (G1)           testTwoOwnersApprovingOneAmendmentAtOnceHaveItSignedOnceAfterBoth
//   one owner, two decisions (G5)            testOneOwnerSendingTwoDecisionsAtOnceHasOneCounted
//   one approval sent twice (G5)             testOneApprovalSentTwiceAtOnceIsCountedOnce
//   nonces asked for at once                 testNoncesAskedForAtOnceAreOnePerAnswerAndWithinTheLimit
//   a nonce redeemed at once                 testOnlyTheOutstandingNonceOfManyIssuedAtOnceIsRedeemed
final class GroupConcurrencyTests: GroupEntityCellTestCase {
    private typealias Ledger = OrganizationVaultCell.LedgerField

    /// How a decision call ended: the status it answered, or the code it
    /// was refused with.
    private enum Outcome: Hashable {
        case answered(String)
        case refused(String)
    }

    /// Every answer waits inside the gate, long enough for another call to
    /// reach the cell if the gate let it in.
    private func widenTheWindow(_ stage: GroupStage) throws {
        let verifier = try XCTUnwrap(stage.verifier)
        verifier.beforeAnswer = {
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
    }

    private func submit(
        _ created: CreatedProposal,
        _ approvalJSON: Data,
        _ decision: OrganizationApprovalDecision,
        as approver: Identity,
        in group: GroupEntityCell
    ) async -> Outcome {
        do {
            let result = try await group.set(
                keypath: decision == .approve ? GroupEntityContract.proposalApprove : GroupEntityContract.proposalReject,
                value: decidePayload(created.proposalID, approvalJSON),
                requester: approver
            )
            guard case .object(let object)? = result, case .string(let status)? = object[Proposal.status] else {
                return .refused("unanswered")
            }
            return .answered(status)
        } catch let error as GroupEntityCellError {
            return .refused(error.reasonCode)
        } catch {
            return .refused(String(describing: error))
        }
    }

    /// Sends every decision at once and returns the outcomes in the order
    /// they were given.
    private func submitAtOnce(
        _ created: CreatedProposal,
        _ decisions: [(json: Data, decision: OrganizationApprovalDecision, approver: Identity)],
        in group: GroupEntityCell
    ) async -> [Outcome] {
        await withTaskGroup(of: (Int, Outcome).self) { tasks in
            for (index, decision) in decisions.enumerated() {
                tasks.addTask {
                    (index, await self.submit(created, decision.json, decision.decision, as: decision.approver, in: group))
                }
            }
            var outcomes = [Outcome](repeating: .refused("not run"), count: decisions.count)
            for await (index, outcome) in tasks {
                outcomes[index] = outcome
            }
            return outcomes
        }
    }

    /// The approver's signed decision over a nonce the group cell issued.
    private func prepared(
        _ created: CreatedProposal,
        _ decision: OrganizationApprovalDecision,
        by approver: Identity,
        in group: GroupEntityCell
    ) async throws -> Data {
        try await approvalJSON(
            created.proposal, by: approver, decision,
            evidence: try await freshAuth(created.proposal, decision, approver: approver, in: group))
    }

    private func record(_ group: GroupEntityCell, _ created: CreatedProposal) throws -> GroupProposalRecord {
        try XCTUnwrap(group.currentLog.records.first { $0.proposal.proposalID == created.proposalID })
    }

    private func credentialCount(_ stage: GroupStage) async throws -> Int {
        rows(try await vaultLedger(stage.vault, as: stage.cellOwner)[Ledger.credentials]).count
    }

    private func journalCount(_ stage: GroupStage) async throws -> Int {
        guard case .integer(let count)? = try await vaultJournalCount(stage) else {
            throw GroupEntityTestFailure(what: "the vault shows no journal count")
        }
        return count
    }

    private func eventKinds(_ group: GroupEntityCell, _ created: CreatedProposal) -> [String] {
        group.currentLog.events.filter { $0.proposalID == created.proposalID }.map(\.kind)
    }

    // MARK: G1

    func testTwoOwnersApprovingOneRoleAtOnceHaveItSignedOnce() async throws {
        let stage = try await makeGroupStage(founderNames: ["kjetil", "sara"])
        let (group, kjetil, sara) = (stage.group, stage.founders[0], stage.founders[1])
        let ada = try await identity("student:ada")
        // One owner is enough for a role.
        let created = try await createProposal(try roleRequest(subject: ada), in: group, as: kjetil)
        let kjetilsApproval = try await prepared(created, .approve, by: kjetil, in: group)
        let sarasApproval = try await prepared(created, .approve, by: sara, in: group)
        let journal = try await journalCount(stage)
        try widenTheWindow(stage)

        let outcomes = await submitAtOnce(created, [
            (kjetilsApproval, .approve, kjetil), (sarasApproval, .approve, sara),
        ], in: group)

        XCTAssertEqual(outcomes.filter { $0 == .answered("signed") }.count, 1, "\(outcomes)")
        XCTAssertEqual(outcomes.filter { $0 == .refused("proposal_not_pending") }.count, 1, "\(outcomes)")
        let journalAfter = try await journalCount(stage)
        XCTAssertEqual(journalAfter, journal + 1, "the bundle was not signed exactly once")
        let credentials = try await credentialCount(stage)
        XCTAssertEqual(credentials, 1)
        let held = try record(group, created)
        XCTAssertEqual(held.status, .signed)
        XCTAssertEqual(held.approvals.count, 1, "an approval was counted after the bundle was signed")
        XCTAssertEqual(eventKinds(group, created).filter { $0 == GroupProposalEventKind.signed }.count, 1)
    }

    func testTwoOwnersApprovingOneAmendmentAtOnceHaveItSignedOnceAfterBoth() async throws {
        let stage = try await makeGroupStage(founderNames: ["kjetil", "sara"])
        let (group, kjetil, sara) = (stage.group, stage.founders[0], stage.founders[1])
        // Governance needs every owner.
        let created = try await createProposal(amendRequest(templateID: OwnershipAgreement.allTwo.templateID), in: group, as: kjetil)
        let kjetilsApproval = try await prepared(created, .approve, by: kjetil, in: group)
        let sarasApproval = try await prepared(created, .approve, by: sara, in: group)
        let journal = try await journalCount(stage)
        let versionBefore = try await vaultState(stage.vault, as: stage.cellOwner)[OrganizationVaultCell.StateField.policyVersion]
        try widenTheWindow(stage)

        let outcomes = await submitAtOnce(created, [
            (kjetilsApproval, .approve, kjetil), (sarasApproval, .approve, sara),
        ], in: group)

        XCTAssertEqual(Set(outcomes), [.answered("pending"), .answered("signed")], "\(outcomes)")
        let journalAfter = try await journalCount(stage)
        XCTAssertEqual(journalAfter, journal + 1, "the amendment was not signed exactly once")
        let held = try record(group, created)
        XCTAssertEqual(held.status, .signed)
        XCTAssertEqual(Set(held.approvals.map(\.approver.uuid)), [kjetil.uuid, sara.uuid])
        XCTAssertEqual(held.approvals.count, 2)
        guard case .integer(let before)? = versionBefore,
              case .integer(let after)? = try await vaultState(stage.vault, as: stage.cellOwner)[
                OrganizationVaultCell.StateField.policyVersion] else {
            return XCTFail("the vault shows no policy version")
        }
        XCTAssertEqual(after, before + 1)
    }

    // MARK: G5

    func testOneOwnerSendingTwoDecisionsAtOnceHasOneCounted() async throws {
        let stage = try await makeGroupStage(founderNames: ["kjetil", "sara"])
        let (group, kjetil) = (stage.group, stage.founders[0])
        // Governance needs both owners, so one approval leaves it waiting.
        let created = try await createProposal(amendRequest(templateID: OwnershipAgreement.allTwo.templateID), in: group, as: kjetil)
        let approval = try await prepared(created, .approve, by: kjetil, in: group)
        let rejection = try await prepared(created, .reject, by: kjetil, in: group)
        let journal = try await journalCount(stage)
        try widenTheWindow(stage)

        let outcomes = await submitAtOnce(created, [
            (approval, .approve, kjetil), (rejection, .reject, kjetil),
        ], in: group)

        let held = try record(group, created)
        XCTAssertEqual(held.approvals.count, 1, "one owner was counted twice: \(outcomes)")
        XCTAssertEqual(held.approvals.first?.approver.uuid, kjetil.uuid)
        let accepted = outcomes.filter {
            if case .answered = $0 { return true }
            return false
        }
        XCTAssertEqual(accepted.count, 1, "\(outcomes)")
        switch held.approvals.first?.decision {
        case .approve?:
            XCTAssertEqual(held.status, .pending)
            XCTAssertEqual(Set(outcomes), [.answered("pending"), .refused("already_decided")])
        case .reject?:
            XCTAssertEqual(held.status, .rejected)
            XCTAssertEqual(Set(outcomes), [.answered("rejected"), .refused("proposal_not_pending")])
        case nil:
            XCTFail("no decision was kept")
        }
        let journalAfter = try await journalCount(stage)
        XCTAssertEqual(journalAfter, journal, "one owner's decision got an amendment signed")
    }

    func testOneApprovalSentTwiceAtOnceIsCountedOnce() async throws {
        let stage = try await makeGroupStage(founderNames: ["kjetil", "sara"])
        let (group, kjetil) = (stage.group, stage.founders[0])
        let created = try await createProposal(amendRequest(templateID: OwnershipAgreement.allTwo.templateID), in: group, as: kjetil)
        let approval = try await prepared(created, .approve, by: kjetil, in: group)
        try widenTheWindow(stage)

        let outcomes = await submitAtOnce(created, [
            (approval, .approve, kjetil), (approval, .approve, kjetil),
        ], in: group)

        XCTAssertEqual(Set(outcomes), [.answered("pending"), .refused("already_decided")], "\(outcomes)")
        let held = try record(group, created)
        XCTAssertEqual(held.approvals.count, 1)
        XCTAssertEqual(eventKinds(group, created).filter { $0 == GroupProposalEventKind.approved }.count, 1)
        // The nonce it answered is used up: the verifier was asked once.
        XCTAssertEqual(stage.verifier?.calls.count, 1)
        XCTAssertEqual(group.outstandingNonceCount, 0)
    }

    // MARK: Nonces

    func testNoncesAskedForAtOnceAreOnePerAnswerAndWithinTheLimit() async throws {
        let stage = try await makeGroupStage()
        let (group, founder) = (stage.group, stage.founder)
        let ada = try await identity("student:ada")
        let limit = GroupApprovalNonceBook.maximumOutstandingPerApprover
        var proposals: [CreatedProposal] = []
        for _ in 0..<(limit + 4) {
            proposals.append(try await createProposal(try roleRequest(subject: ada), in: group, as: founder))
        }

        // One proposal asked for many times at once: one nonce stands.
        let first = try XCTUnwrap(proposals.first)
        let repeated = await withTaskGroup(of: Bool.self, returning: [Bool].self) { tasks in
            for _ in 0..<8 {
                tasks.addTask {
                    (try? await self.challenge(first.proposalID, .approve, as: founder, in: group)) != nil
                }
            }
            return await tasks.reduce(into: []) { $0.append($1) }
        }
        XCTAssertEqual(repeated.filter { $0 }.count, 8, "a repeated request for a nonce was refused")
        XCTAssertEqual(group.outstandingNonceCount, 1)

        // Every proposal asked for at once: each is answered, and the
        // approver holds no more than the limit. What made room was the
        // approver's own oldest.
        let answers = await withTaskGroup(of: IssuedChallenge?.self, returning: [IssuedChallenge?].self) { tasks in
            for created in proposals {
                tasks.addTask { try? await self.challenge(created.proposalID, .approve, as: founder, in: group) }
            }
            return await tasks.reduce(into: []) { $0.append($1) }
        }
        XCTAssertEqual(answers.compactMap { $0 }.count, proposals.count, "a request for a nonce was refused")
        XCTAssertEqual(group.outstandingNonceCount, limit)
    }

    func testOnlyTheOutstandingNonceOfManyIssuedAtOnceIsRedeemed() async throws {
        let stage = try await makeGroupStage()
        let (group, founder) = (stage.group, stage.founder)
        let ada = try await identity("student:ada")
        let created = try await createProposal(try roleRequest(subject: ada), in: group, as: founder)
        let journal = try await journalCount(stage)

        // Six nonces asked for at once; each replaces the one before.
        let issued = await withTaskGroup(of: IssuedChallenge?.self, returning: [IssuedChallenge].self) { tasks in
            for _ in 0..<6 {
                tasks.addTask { try? await self.challenge(created.proposalID, .approve, as: founder, in: group) }
            }
            return await tasks.reduce(into: []) { if let issued = $1 { $0.append(issued) } }
        }
        XCTAssertEqual(issued.count, 6)
        XCTAssertEqual(Set(issued.map(\.nonce)).count, 6, "a nonce was issued twice")
        XCTAssertEqual(group.outstandingNonceCount, 1)

        // An answer to each, all sent at once: only the one over the nonce
        // that stands is taken, and the role is signed once.
        var decisions: [(json: Data, decision: OrganizationApprovalDecision, approver: Identity)] = []
        for answer in issued {
            let json = try await approvalJSON(
                created.proposal, by: founder, .approve,
                evidence: evidence(challenge: answer.challenge, approver: founder))
            decisions.append((json, .approve, founder))
        }
        try widenTheWindow(stage)
        let outcomes = await submitAtOnce(created, decisions, in: group)

        XCTAssertEqual(outcomes.filter { $0 == .answered("signed") }.count, 1, "\(outcomes)")
        for outcome in outcomes where outcome != .answered("signed") {
            XCTAssertTrue(
                [.refused(GroupApprovalNonceRefusal.challengeMismatch.rawValue), .refused("proposal_not_pending")]
                    .contains(outcome),
                "\(outcome)")
        }
        let journalAfter = try await journalCount(stage)
        XCTAssertEqual(journalAfter, journal + 1)
        XCTAssertEqual(try record(group, created).approvals.count, 1)
        XCTAssertEqual(group.outstandingNonceCount, 0)
    }
}
