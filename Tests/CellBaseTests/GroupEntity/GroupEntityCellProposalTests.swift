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

// PDD informasjonssystemer-gruppeentitet, WP11, design §4 and §5.
// test.ge.approve: an owner proposes through the group cell, each owner
// decides with their own key and a passkey assertion bound to the proposal,
// the decision and the approver, and the vault signs when the policy's rule
// is met. What the owners proposed and decided is in the group's log; the
// vault's journal holds only what the group key signed.

extension GroupEntityCellTests {
    private typealias VaultField = OrganizationVaultCell.StateField
    private typealias Ledger = OrganizationVaultCell.LedgerField

    private func logKinds(_ group: GroupEntityCell) -> [String] {
        group.currentLog.events.map(\.kind)
    }

    private func record(_ group: GroupEntityCell, _ created: CreatedProposal) throws -> GroupProposalRecord {
        try XCTUnwrap(group.currentLog.records.first { $0.proposal.proposalID == created.proposalID })
    }

    /// Creates a role proposal for `subject` and has `approver` approve it.
    /// Returns the id of the credential the vault signed.
    private func issueThroughGroup(_ stage: GroupStage, to subject: Identity, role: String = TestRole.student) async throws -> String {
        let created = try await createProposal(try roleRequest(subject: subject, role: role), in: stage.group, as: stage.founder)
        let decided = try await decide(created, in: stage.group, as: stage.founder)
        XCTAssertEqual(decided[Proposal.status], .string("signed"))
        guard case .string(let credentialID)? = decided[Proposal.resultRef] else {
            throw GroupEntityTestFailure(what: "no credential id: \(decided)")
        }
        return credentialID
    }

    // MARK: The flow

    func testOwnerCreatesApprovesAndTheVaultIssuesTheRole() async throws {
        let stage = try await makeGroupStage()
        let (group, founder) = (stage.group, stage.founder)
        let student = await identity("student:ada", displayName: "Ada")
        let events = GroupTestFlowCollector()
        let feed = try await group.flow(requester: stage.founders[0])
        events.cancellable = feed.sink(receiveCompletion: { _ in }, receiveValue: { events.append($0) })

        // 1. The owner proposes. The vault builds the proposal; the proposer
        //    is the requester, and the summary is the vault's own.
        let created = try await createProposal(try roleRequest(subject: student), in: group, as: founder)
        XCTAssertEqual(created.proposal.proposer, try descriptor(founder))
        XCTAssertEqual(created.proposal.actionClass, OrganizationActionClass.roleIssue)
        XCTAssertEqual(created.proposal.organizationAnchorID, stage.definition.anchor.id)
        // Signed: a code with the ids. Shown: the group's language, the
        // role's label and the fingerprint of what is signed.
        let signed = try XCTUnwrap(OrganizationSummary.decode(created.proposal.payloadSummary))
        XCTAssertEqual(signed.code, OrganizationSummary.Code.roleIssue.rawValue)
        XCTAssertEqual(signed.text("role"), TestRole.student)
        XCTAssertTrue(created.summary.contains("gir rollen «Student»"), created.summary)
        XCTAssertFalse(created.summary.contains(TestRole.student), created.summary)
        XCTAssertTrue(created.summary.hasSuffix(" Ref. \(GroupLabels.fingerprint(created.proposal.payloadSummary))."))
        XCTAssertEqual(created.rule, .string(OwnershipAgreement.rolesRuleID))
        XCTAssertEqual(created.expiresAt, "2026-12-09T12:00:00Z")
        var journal = try await vaultJournalCount(stage)
        XCTAssertEqual(journal, .integer(1), "a proposal signs nothing")

        // 2. It waits where every owner sees it.
        var state = try await groupState(group, as: founder)
        XCTAssertEqual(state[GroupState.hasProposals], .bool(true))
        let waiting = rows(state[GroupState.proposals])
        XCTAssertEqual(waiting.count, 1)
        XCTAssertEqual(waiting.first?["id"], .string(created.proposalID))
        XCTAssertEqual(waiting.first?["title"], .string("Gi rolle"))
        // Said as the vault's summary, then the summary as the challenge
        // shows it.
        XCTAssertEqual(waiting.first?["summary"], .string("Sammendraget hvelvet har laget, vist på norsk: " + created.summary))
        XCTAssertEqual(waiting.first?[Proposal.proposalHash], .string(created.proposalHash.base64EncodedString()))
        XCTAssertEqual(
            waiting.first?["rule"],
            .string("Krever én eier. Ingen har godkjent ennå. Utløper 09.12.2026.")
        )
        XCTAssertEqual(waiting.first?["decidedByRequester"], .bool(false))

        // 3. The owner approves with their own key and a passkey assertion
        //    over the nonce the group cell issued. One owner is enough for a
        //    role, so the vault signs.
        let issued = try await challenge(created.proposalID, .approve, as: founder, in: group)
        let approval = try await approvalJSON(
            created.proposal, by: founder, .approve,
            evidence: evidence(challenge: issued.challenge, approver: founder))
        guard case .object(let decided)? = try await group.set(
            keypath: GroupEntityContract.proposalApprove,
            value: decidePayload(created.proposalID, approval),
            requester: founder
        ) else {
            return XCTFail("the approval was not answered")
        }
        XCTAssertEqual(decided[Proposal.proposalID], .string(created.proposalID))
        XCTAssertEqual(decided[Proposal.status], .string("signed"))
        XCTAssertEqual(decided[Proposal.statusReason], .null)
        guard case .string(let credentialID)? = decided[Proposal.resultRef] else {
            return XCTFail("the decision carries no credential id: \(decided)")
        }
        let asked = try XCTUnwrap(stage.verifier?.calls)
        XCTAssertEqual(asked.count, 1)
        XCTAssertEqual(asked.first?.approverUUID, founder.uuid)
        // The verifier was asked about the challenge bound to this proposal,
        // this decision, this approver and the nonce the cell issued,
        // computed here on its own.
        XCTAssertEqual(asked.first?.challenge, GroupApprovalChallenge.challenge(
            proposalHash: created.proposalHash,
            decision: .approve,
            approverUUID: founder.uuid,
            nonce: issued.nonce
        ))

        // 4. The signed credential is in the vault's ledger, with the journal
        //    entry that says who approved it.
        let ledger = try await vaultLedger(stage.vault, as: stage.cellOwner)
        let credentials = rows(ledger[Ledger.credentials])
        XCTAssertEqual(credentials.map { $0[Ledger.id] }, [.string(credentialID)])
        guard case .data(let credentialJSON)? = credentials.first?[Ledger.credentialJSON] else {
            return XCTFail("the ledger carries no credential bytes")
        }
        let credential = try JSONDecoder().decode(VCClaim.self, from: credentialJSON)
        XCTAssertEqual(credential.credentialSubject[OrganizationRoleCredential.Field.role], .string(TestRole.student))
        XCTAssertEqual(try OrganizationRoleCredential.payloadHash(of: credential), created.proposal.payloadHash)
        let entries = rows(ledger[Ledger.journal])
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries.last?["proposalHash"], .string(created.proposalHash.base64EncodedString()))
        XCTAssertEqual(entries.last?["approverUUIDs"], .list([.string(founder.uuid)]))
        journal = try await vaultJournalCount(stage)
        XCTAssertEqual(journal, .integer(2))

        // The log shows created, approved, signed, and storage holds it. The
        // record keeps a reference to the credential, not its bytes.
        let log = try await groupLog(group, as: founder)
        XCTAssertEqual(log[Proposal.intact], .bool(true))
        XCTAssertEqual(rows(log[Proposal.events]).map { $0["kind"] }, [
            .string("genesis"), .string("created"), .string("approved"), .string("signed"),
        ])
        XCTAssertEqual(rows(log[Proposal.events]).dropFirst().map { $0[Proposal.proposalID] }, [
            .string(created.proposalID), .string(created.proposalID), .string(created.proposalID),
        ])
        let logged = try XCTUnwrap(rows(log[Proposal.records]).first)
        XCTAssertEqual(logged[Proposal.status], .string("signed"))
        XCTAssertEqual(logged[Proposal.resultRef], .string(credentialID))
        XCTAssertEqual(rows(logged["approvals"]).map { $0["approverUUID"] }, [.string(founder.uuid)])
        XCTAssertEqual(rows(logged["approvals"]).map { $0["decision"] }, [.string("approve")])
        let stored = try await storedLog(of: group)
        XCTAssertEqual(stored, group.currentLog)
        XCTAssertTrue(stored.isIntact())
        XCTAssertEqual(stored.records.first?.resultRef, credentialID)
        XCTAssertEqual(stored.records.first?.approvals.first?.approver, try descriptor(founder))
        let storedCell = try await storedGroupCell(uuid: group.uuid)
        let storedBytes = try XCTUnwrap(storedCell.persistedLogData)
        XCTAssertNil(
            storedBytes.range(of: credential.proof.signatureData.base64EncodedData()),
            "the signed credential stays in the vault"
        )

        // What the owners see afterwards.
        state = try await groupState(group, as: founder)
        XCTAssertEqual(state[GroupState.hasProposals], .bool(false))
        XCTAssertEqual(state[GroupState.rolesCount], .string("1 aktiv"))
        let role = try XCTUnwrap(rows(state[GroupState.roles]).first)
        XCTAssertEqual(role["id"], .string(credentialID))
        XCTAssertEqual(role["status"], .string("aktiv"))
        XCTAssertEqual(role["revocable"], .bool(true))
        XCTAssertEqual(role["detail"], .string("Student · 2026 · gyldig til 30.06.2027 · gitt av kjetil"))
        let told = rows(state[GroupState.journal]).compactMap { row -> String? in
            if case .string(let what)? = row["what"] { return what }
            return nil
        }
        // One line per decision: the group's creation and the role, with
        // who approved it. The proposal and its approval are that decision.
        XCTAssertEqual(told, [
            "Gruppa opprettet med policy v1 (kjetil eneste eier)",
            "Rollen «Student» gitt til Ada, godkjent av kjetil",
        ])
        let codes = rows(state[GroupState.journal]).map { $0["whatCode"] }
        XCTAssertEqual(codes, [.string("journal.genesis-one-owner"), .string("journal.role-issued")])

        // The feed carried one event per transition, with the id and nothing
        // else.
        for topic in [
            GroupEntityCell.proposalCreatedTopic,
            GroupEntityCell.proposalApprovedTopic,
            GroupEntityCell.proposalSignedTopic,
        ] {
            let event = try await awaitEvent(topic, in: events)
            XCTAssertEqual(event.origin, group.uuid)
            guard case .object(let content) = event.content else {
                XCTFail("\(topic) carries no object")
                continue
            }
            XCTAssertEqual(content, [Proposal.proposalID: .string(created.proposalID)])
        }
    }

    func testRoleRecipientIsResolvedByTheInstalledResolverOrRefused() async throws {
        var stage = try await makeGroupStage()
        var (group, founder) = (stage.group, stage.founder)
        let student = await identity("student:ola", displayName: "Ola Student")
        var request = try roleRequest(subject: student)
        request[Proposal.subject] = nil
        request[Proposal.recipient] = .string("K7QX-2M")

        await assertGroupError(.refused("recipient_resolver_unavailable"), "a reference with no resolver") {
            try await group.set(keypath: GroupEntityContract.proposalCreate, value: .object(request), requester: founder)
        }
        // The host's recipient directory is an adapter, fixed when the host
        // is made: the next process has one.
        recipientResolver = StubRecipientResolver(table: ["K7QX-2M": try descriptor(student)])
        stage = try await restartGroup(stage)
        group = stage.group
        founder = stage.founder
        let readmitted = await admit(founder, to: group)
        XCTAssertEqual(readmitted, .signed)
        var unknown = request
        unknown[Proposal.recipient] = .string("ZZZZ-00")
        await assertGroupError(.refused("recipient_unknown"), "a reference the resolver does not know") {
            try await group.set(keypath: GroupEntityContract.proposalCreate, value: .object(unknown), requester: founder)
        }
        var neither = request
        neither[Proposal.recipient] = nil
        await assertGroupError(.invalidPayload("subject_missing"), "neither subject nor recipient") {
            try await group.set(keypath: GroupEntityContract.proposalCreate, value: .object(neither), requester: founder)
        }
        XCTAssertEqual(group.currentLog.records.count, 0)

        let created = try await createProposal(request, in: group, as: founder)
        let payload = try record(group, created).payloadJSON
        let credential = try JSONDecoder().decode(VCClaim.self, from: payload)
        let expected = try IdentityLinkProtocolService.did(for: try descriptor(student))
        XCTAssertEqual(credential.credentialSubject["id"], .string(expected))

        // What the cell cannot build a proposal from.
        await assertGroupError(.invalidPayload("kind_missing"), "no kind") {
            try await group.set(keypath: GroupEntityContract.proposalCreate, value: .object([:]), requester: founder)
        }
        await assertGroupError(.invalidPayload("kind_unsupported"), "a kind the group does not have") {
            try await group.set(
                keypath: GroupEntityContract.proposalCreate,
                value: .object([Proposal.kind: .string("payment.send")]),
                requester: founder
            )
        }
        var badSubject = try roleRequest(subject: student)
        badSubject[Proposal.subject] = .object(["uuid": .string(student.uuid)])
        await assertGroupError(.invalidPayload("subject_undecodable"), "half a descriptor") {
            try await group.set(keypath: GroupEntityContract.proposalCreate, value: .object(badSubject), requester: founder)
        }
        var badDate = try roleRequest(subject: student)
        badDate[Proposal.validUntil] = .string("neste sommer")
        await assertGroupError(.refused("validUntil_invalid"), "a date the vault cannot read") {
            try await group.set(keypath: GroupEntityContract.proposalCreate, value: .object(badDate), requester: founder)
        }
        await assertGroupError(.refused("credential_unknown"), "revoking a credential the vault never issued") {
            try await group.set(
                keypath: GroupEntityContract.proposalCreate,
                value: .object(self.revokeRequest(["urn:uuid:ukjent"])),
                requester: founder
            )
        }
        XCTAssertEqual(group.currentLog.records.count, 1)
    }

    // MARK: The stop

    func testScaffoldOwnerStopsThroughTheServerSidePathAndNothingIsSignedAfterwards() async throws {
        let stage = try await makeGroupStage()
        let (group, founder) = (stage.group, stage.founder)
        let student = await identity("student:ada", displayName: "Ada")
        let waiting = try await createProposal(try roleRequest(subject: student), in: group, as: founder)
        let payloadJSON = try record(group, waiting).payloadJSON

        try await requestStop(on: stage.vault, as: stage.nodeOwner, reason: "Stoppet av drift etter varsel fra eierne.")

        // The owner can neither propose nor decide.
        let roleValue = ValueType.object(try roleRequest(subject: student, role: TestRole.researcher))
        await assertGroupError(.stopped, "proposal.create on a stopped group") {
            try await group.set(keypath: GroupEntityContract.proposalCreate, value: roleValue, requester: founder)
        }
        await assertGroupError(.stopped, "proposal.approve on a stopped group") {
            try await self.decide(waiting, in: group, as: founder)
        }
        await assertGroupError(.stopped, "proposal.reject on a stopped group") {
            try await self.decide(waiting, in: group, as: founder, .reject)
        }
        // The refusal sits where the key is used: the group's own cell
        // identity, with a bundle that would bind the group, signs nothing.
        let bundle = try await bundleJSON(waiting.proposal, approvedBy: [founder])
        await assertVaultError(.stopped, "sign as the group identity on a stopped vault") {
            try await self.sign(bundleJSON: bundle, payloadJSON: payloadJSON, in: stage.vault, as: stage.cellOwner)
        }
        let journal = try await vaultJournalCount(stage)
        XCTAssertEqual(journal, .integer(1))
        XCTAssertEqual(logKinds(group), ["genesis", "created"], "no decision was recorded")
        XCTAssertEqual(stage.verifier?.calls.count, 0, "a stopped group does not even ask for the passkey")

        // Reads still work and say that the group is stopped.
        let state = try await groupState(group, as: founder)
        XCTAssertEqual(state[GroupState.stopped], .bool(true))
        XCTAssertEqual(state[GroupState.phase], .string("ready"))
        XCTAssertEqual(rows(state[GroupState.proposals]).count, 1)
        let log = try await groupLog(group, as: founder)
        XCTAssertEqual(rows(log[Proposal.records]).map { $0[Proposal.status] }, [.string("pending")])
    }

    // MARK: Log and journal

    func testRejectionAndPendingApprovalsAreInTheGroupLogNotTheVaultJournal() async throws {
        let stage = try await makeGroupStage(founderNames: ["kjetil", "petter"])
        let group = stage.group
        let (kjetil, petter) = (stage.founders[0], stage.founders[1])
        let sara = await identity("founder:sara", displayName: "sara")
        let events = GroupTestFlowCollector()
        let feed = try await group.flow(requester: stage.founders[0])
        events.cancellable = feed.sink(receiveCompletion: { _ in }, receiveValue: { events.append($0) })

        // A new owner needs every owner. One approval leaves it waiting.
        let first = try await createProposal(amendRequest(addOwner: try descriptor(sara)), in: group, as: kjetil)
        XCTAssertEqual(first.rule, .string(OwnershipAgreement.governanceRuleID))
        let approved = try await decide(first, in: group, as: kjetil)
        XCTAssertEqual(approved[Proposal.status], .string("pending"))
        XCTAssertEqual(approved[Proposal.resultRef], .null)
        var state = try await groupState(group, as: petter)
        let row = try XCTUnwrap(rows(state[GroupState.proposals]).first)
        XCTAssertEqual(row["title"], .string("Legg til sara som eier (policy v2)"))
        XCTAssertEqual(row["titleCode"], .string("proposal.title.owner-add"))
        XCTAssertEqual(row["rule"], .string("Krever alle eiere. 1 har godkjent. Utløper 09.12.2026."))
        XCTAssertEqual(row["decidedByRequester"], .bool(false))

        // The other owner rejects. That is final, and nothing reached the
        // vault at any point.
        let rejected = try await decide(first, in: group, as: petter, .reject)
        XCTAssertEqual(rejected[Proposal.status], .string("rejected"))
        var journal = try await vaultJournalCount(stage)
        XCTAssertEqual(journal, .integer(1))
        var ledger = try await vaultLedger(stage.vault, as: stage.cellOwner)
        XCTAssertEqual(ledger[Ledger.policyVersion], .integer(1))
        XCTAssertEqual(rows(ledger[Ledger.journal]).count, 1)

        // The pending approval and the rejection are in the group's log.
        XCTAssertEqual(logKinds(group), ["genesis", "created", "approved", "rejected"])
        let stored = try await storedLog(of: group)
        XCTAssertEqual(stored, group.currentLog)
        XCTAssertEqual(stored.records.first?.status, .rejected)
        XCTAssertEqual(stored.records.first?.approvals.map(\.decision), [.approve, .reject])
        XCTAssertEqual(stored.records.first?.approvals.map(\.approver.uuid), [kjetil.uuid, petter.uuid])
        XCTAssertEqual(Array(stored.events.map(\.actorUUID).suffix(3)), [kjetil.uuid, kjetil.uuid, petter.uuid])
        let rejectedEvent = try await awaitEvent(GroupEntityCell.proposalRejectedTopic, in: events)
        XCTAssertEqual(rejectedEvent.origin, group.uuid)

        // A rejected proposal takes no more decisions.
        let kindsBefore = logKinds(group)
        await assertGroupError(.refused("proposal_not_pending"), "a decision on a rejected proposal") {
            try await self.decide(first, in: group, as: petter)
        }
        let sealedJournal = try await vaultJournalCount(stage)
        XCTAssertEqual(sealedJournal, .integer(1), "the refused decision reached the vault")
        XCTAssertEqual(logKinds(group), kindsBefore, "the refused decision was noted in the log")
        let awaited1 = try await storedLog(of: group)
        XCTAssertEqual(awaited1, group.currentLog)
        state = try await groupState(group, as: kjetil)
        XCTAssertEqual(state[GroupState.hasProposals], .bool(false))
        let told = rows(state[GroupState.journal]).map { $0["what"] }
        // The decision is the rejection; the approval before it led to none.
        XCTAssertTrue(told.contains(.string("Avvist av petter: Legg til sara som eier (policy v2)")), "\(told)")
        XCTAssertFalse(told.contains { value -> Bool in
            if case .string(let what)? = value { return what.contains("Godkjent av kjetil") }
            return false
        }, "\(told)")

        // Proposed again and approved by both, the vault adopts policy v2,
        // and the journal gets its one entry for it.
        let second = try await createProposal(amendRequest(addOwner: try descriptor(sara)), in: group, as: petter)
        let one = try await decide(second, in: group, as: petter)
        XCTAssertEqual(one[Proposal.status], .string("pending"))
        journal = try await vaultJournalCount(stage)
        XCTAssertEqual(journal, .integer(1))
        let two = try await decide(second, in: group, as: kjetil)
        XCTAssertEqual(two[Proposal.status], .string("signed"))
        XCTAssertEqual(two[Proposal.resultRef], .string("2"))
        ledger = try await vaultLedger(stage.vault, as: stage.cellOwner)
        XCTAssertEqual(ledger[Ledger.policyVersion], .integer(2))
        let entries = rows(ledger[Ledger.journal])
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries.last?["approverUUIDs"], .list([kjetil.uuid, petter.uuid].sorted().map(ValueType.string)))

        // The new owner is an owner from here: admitted by the policy in
        // force, with no change to any contract.
        let probe = try await group.get(keypath: GroupEntityContract.admission, requester: sara)
        XCTAssertEqual(probe, .bool(true))
        let admitted = await admit(sara, to: group)
        XCTAssertEqual(admitted, .signed)
        state = try await groupState(group, as: sara)
        XCTAssertEqual(rows(state[GroupState.owners]).map { $0["name"] }, [.string("kjetil"), .string("petter"), .string("sara")])
        XCTAssertEqual(state[GroupState.policyLabel], .string("Policy v2 · siden 02.12.2026"))
    }

    func testARejectionStillVetoesWhenStorageTurnsTheRecordBackToPending() async throws {
        let stage = try await makeGroupStage(founderNames: ["kjetil", "petter"])
        let (kjetil, petter) = (stage.founders[0], stage.founders[1])
        let ada = await identity("student:ada", displayName: "Ada")

        // One owner is enough for a role. Kjetil rejects it.
        let created = try await createProposal(try roleRequest(subject: ada), in: stage.group, as: kjetil)
        let rejected = try await decide(created, in: stage.group, as: kjetil, .reject)
        XCTAssertEqual(rejected[Proposal.status], .string("rejected"))

        // Someone with the disk turns the record back to pending. The events
        // are left as they were, so the chain still verifies.
        var tampered = try await storedLog(of: stage.group)
        tampered.records[0].status = .pending
        XCTAssertTrue(tampered.isIntact())
        try await rewriteStoredLog(of: stage.group, to: try GroupEntityCell.jsonData(tampered))
        let restarted = try await restartGroup(stage)
        let admitted = await admit(petter, to: restarted.group)
        XCTAssertEqual(admitted, .signed)
        XCTAssertEqual(try record(restarted.group, created).status, .pending)

        // Petter approves. Kjetil's rejection is still a veto: nothing is
        // signed, and the record is over as the rejection said.
        let decided = try await decide(created, in: restarted.group, as: petter)
        XCTAssertEqual(decided[Proposal.status], .string("rejected"))
        XCTAssertEqual(decided[Proposal.resultRef], .null)
        let journal = try await vaultJournalCount(restarted)
        XCTAssertEqual(journal, .integer(1), "the vault signed a role an owner rejected")
        let ledger = try await vaultLedger(restarted.vault, as: restarted.cellOwner)
        XCTAssertEqual(rows(ledger[Ledger.credentials]), [])
        XCTAssertEqual(try record(restarted.group, created).status, .rejected)
        XCTAssertEqual(logKinds(restarted.group).suffix(2), ["approved", "rejected"])
    }

    // MARK: One owner, one key

    func testOneOwnerOneKeySecondDecisionFromSamePersonIsRefused() async throws {
        let stage = try await makeGroupStage(founderNames: ["kjetil", "petter"])
        let group = stage.group
        let kjetil = stage.founders[0]
        let sara = await identity("founder:sara", displayName: "sara")
        let created = try await createProposal(amendRequest(addOwner: try descriptor(sara)), in: group, as: kjetil)

        let first = try await decide(created, in: group, as: kjetil)
        XCTAssertEqual(first[Proposal.status], .string("pending"))

        // The same person again, with a new signature and a new passkey
        // assertion each time: still one decision.
        await assertGroupError(.refused("already_decided"), "a second approval from the same owner") {
            try await self.decide(created, in: group, as: kjetil)
        }
        await assertGroupError(.refused("already_decided"), "a rejection after the same owner's approval") {
            try await self.decide(created, in: group, as: kjetil, .reject)
        }
        let kept = try record(group, created)
        XCTAssertEqual(kept.status, .pending)
        XCTAssertEqual(kept.approvals.map(\.approver.uuid), [kjetil.uuid])
        XCTAssertEqual(logKinds(group), ["genesis", "created", "approved"])
        let journal = try await vaultJournalCount(stage)
        XCTAssertEqual(journal, .integer(1), "one owner's approval twice is not two owners")
        let state = try await groupState(group, as: kjetil)
        XCTAssertEqual(rows(state[GroupState.proposals]).first?["decidedByRequester"], .bool(true))
    }

    func testPolicyWithTwoMembersSharingAKeyIsRefused() async throws {
        let stage = try await makeGroupStage()
        let (group, founder) = (stage.group, stage.founder)
        let own = try descriptor(founder)
        let other = await identity("founder:sara", displayName: "sara")

        // A second owner entry with the founder's key under another uuid: one
        // key that would count as two owners.
        var sameKey = own
        sameKey.uuid = UUID().uuidString
        sameKey.displayName = "kjetil (mobil)"
        await assertGroupError(.refused("duplicate_owner_key"), "a second owner with the same key bytes") {
            try await self.createProposal(self.amendRequest(addOwner: sameKey), in: group, as: founder)
        }
        // The same uuid with another key.
        var sameUUID = try descriptor(other)
        sameUUID.uuid = own.uuid
        await assertGroupError(.refused("duplicate_owner"), "a second owner with the same uuid") {
            try await self.createProposal(self.amendRequest(addOwner: sameUUID), in: group, as: founder)
        }

        // Other next policies the cell does not build.
        await assertGroupError(.refused("nothing_to_amend"), "an amendment that changes nothing") {
            try await self.createProposal(self.amendRequest(templateID: OwnershipAgreement.rolesOneGovernanceAll.templateID), in: group, as: founder)
        }
        await assertGroupError(.invalidPayload("templateID_unknown"), "a template that does not exist") {
            try await self.createProposal(self.amendRequest(templateID: "alle-bestemmer"), in: group, as: founder)
        }
        await assertGroupError(.refused("quorum_cannot_be_met"), "two owners required of one") {
            try await self.createProposal(self.amendRequest(templateID: OwnershipAgreement.allTwo.templateID), in: group, as: founder)
        }
        await assertGroupError(.refused("no_owners"), "removing the only owner") {
            try await self.createProposal(self.amendRequest(removeOwnerUUID: own.uuid), in: group, as: founder)
        }
        await assertGroupError(.refused("owner_unknown"), "removing someone who is not an owner") {
            try await self.createProposal(self.amendRequest(removeOwnerUUID: other.uuid), in: group, as: founder)
        }
        XCTAssertEqual(logKinds(group), ["genesis"])
        XCTAssertEqual(group.currentLog.records.count, 0)

        // The next policy the cell does build keeps the chain: same id, the
        // next version, the hash of the one it replaces.
        let created = try await createProposal(amendRequest(addOwner: try descriptor(other)), in: group, as: founder)
        let next = try JSONDecoder().decode(GovernancePolicy.self, from: try record(group, created).payloadJSON)
        let current = try stage.definition.initialPolicy()
        XCTAssertEqual(next.policyID, current.policyID)
        XCTAssertEqual(next.version, 2)
        XCTAssertEqual(next.previousPolicyHash, try current.policyHash())
        XCTAssertEqual(next.owners, [own, try descriptor(other)])
        XCTAssertEqual(GroupEntityCell.templateID(of: next), OwnershipAgreement.rolesOneGovernanceAll.templateID)
        XCTAssertEqual(next.members.first?.validFrom, FixtureGroup.sealedAt, "the founder is an owner since genesis")
        XCTAssertEqual(next.members.last?.validFrom, "2026-12-02T12:00:00Z")
    }

    // MARK: Fresh auth

    func testApprovalWithoutFreshAuthOrWithoutVerifierIsRefused() async throws {
        let stage = try await makeGroupStage(verifier: false)
        let (group, founder) = (stage.group, stage.founder)
        let student = await identity("student:ada", displayName: "Ada")
        let created = try await createProposal(try roleRequest(subject: student), in: group, as: founder)

        // The owner's signature alone is not enough: the web identity's key
        // is held by the server.
        let bare = try await approvalJSON(created.proposal, by: founder, evidence: nil)
        await assertGroupError(.refused("fresh_auth_required"), "an approval without a passkey assertion") {
            try await group.set(
                keypath: GroupEntityContract.proposalApprove,
                value: self.decidePayload(created.proposalID, bare),
                requester: founder
            )
        }
        let bareRejection = try await approvalJSON(created.proposal, by: founder, .reject, evidence: nil)
        await assertGroupError(.refused("fresh_auth_required"), "a rejection without a passkey assertion") {
            try await group.set(
                keypath: GroupEntityContract.proposalReject,
                value: self.decidePayload(created.proposalID, bareRejection),
                requester: founder
            )
        }

        // With an assertion and nothing installed to verify it, nothing is
        // taken on trust.
        await assertGroupError(.refused("fresh_auth_unavailable"), "an approval with no verifier installed") {
            try await self.decide(created, in: group, as: founder)
        }
        XCTAssertEqual(try record(group, created).approvals, [])
        XCTAssertEqual(logKinds(group), ["genesis", "created"])
        var journal = try await vaultJournalCount(stage)
        XCTAssertEqual(journal, .integer(1))

        // The next process's host has a verifier, and the same owner's
        // approval counts.
        let verifier = StubFreshAuthVerifier()
        freshAuthVerifier = verifier
        let restarted = try await restartGroup(stage)
        let readmitted = await admit(founder, to: restarted.group)
        XCTAssertEqual(readmitted, .signed)
        let decided = try await decide(created, in: restarted.group, as: founder)
        XCTAssertEqual(decided[Proposal.status], .string("signed"))
        XCTAssertEqual(verifier.calls.count, 1)
        journal = try await vaultJournalCount(restarted)
        XCTAssertEqual(journal, .integer(2))
    }

    func testAssertionGivenForRejectCannotBeUsedToApprove() async throws {
        let stage = try await makeGroupStage(founderNames: ["kjetil", "petter"])
        let group = stage.group
        let (kjetil, petter) = (stage.founders[0], stage.founders[1])
        let student = await identity("student:ada", displayName: "Ada")
        let created = try await createProposal(try roleRequest(subject: student), in: group, as: kjetil)
        let other = try await createProposal(try roleRequest(subject: student, role: TestRole.researcher), in: group, as: kjetil)

        // `outstanding`: kjetil holds a nonce for approving this proposal,
        // and the evidence is held to it. Without one the answer would be
        // refused for want of a nonce before its challenge is looked at.
        func refused(
            _ what: String, _ evidence: IdentityLinkFreshAuthEvidence, outstanding: Bool = false, line: UInt = #line
        ) async throws {
            if outstanding == false {
                _ = try await self.challenge(created.proposalID, .approve, as: kjetil, in: group)
            }
            let approval = try await approvalJSON(created.proposal, by: kjetil, evidence: evidence)
            await assertGroupError(.refused("fresh_auth_challenge_mismatch"), what, line: line) {
                try await group.set(
                    keypath: GroupEntityContract.proposalApprove,
                    value: self.decidePayload(created.proposalID, approval),
                    requester: kjetil
                )
            }
        }

        // The passkey answered "reject". The server, which holds the key
        // that signs the approval, cannot turn that into an approval.
        try await refused(
            "an assertion given to reject, placed in an approval",
            try await freshAuth(created.proposal, .reject, approver: kjetil)
        )
        // Nor one another owner gave, or one given for another proposal.
        try await refused(
            "another owner's assertion",
            try await freshAuth(created.proposal, .approve, approver: petter)
        )
        try await refused(
            "an assertion for another proposal",
            try await freshAuth(other.proposal, .approve, approver: kjetil)
        )
        // The stated challenge is right, and the client data the passkey
        // signed carries another.
        var swapped = try await freshAuth(created.proposal, .approve, approver: kjetil)
        swapped.clientDataJSON = try await freshAuth(created.proposal, .reject, approver: kjetil).clientDataJSON
        try await refused("client data that carries another challenge", swapped, outstanding: true)
        var without = try await freshAuth(created.proposal, .approve, approver: kjetil)
        without.clientDataJSON = Data(#"{"type":"webauthn.get"}"#.utf8)
        try await refused("client data that carries no challenge", without, outstanding: true)
        // Evidence with no client data the cell can read: the stated
        // challenge is then the cell's only binding, and it is checked.
        for (what, wrong) in [
            ("given to reject", try await freshAuth(created.proposal, .reject, approver: kjetil)),
            ("another owner's", try await freshAuth(created.proposal, .approve, approver: petter)),
            ("for another proposal", try await freshAuth(other.proposal, .approve, approver: kjetil)),
        ] {
            var bare = wrong
            bare.clientDataJSON = nil
            try await refused("an assertion \(what), with no client data", bare)
            bare.clientDataJSON = Data("not json".utf8)
            try await refused("an assertion \(what), with client data that is not JSON", bare)
        }

        XCTAssertEqual(stage.verifier?.calls.count, 0, "none of these reached the verifier")
        XCTAssertEqual(try record(group, created).approvals, [])
        let journal = try await vaultJournalCount(stage)
        XCTAssertEqual(journal, .integer(1))

        // The assertion given to reject does what it was given for.
        let rejection = try await approvalJSON(
            created.proposal, by: kjetil, .reject,
            evidence: try await freshAuth(created.proposal, .reject, approver: kjetil)
        )
        let rejected = try await group.set(
            keypath: GroupEntityContract.proposalReject,
            value: decidePayload(created.proposalID, rejection),
            requester: kjetil
        )
        guard case .object(let answer)? = rejected else {
            return XCTFail("the rejection was not answered")
        }
        XCTAssertEqual(answer[Proposal.status], .string("rejected"))
    }

    func testStaleOrFutureFreshAuthIsRefused() async throws {
        let stage = try await makeGroupStage()
        let (group, founder) = (stage.group, stage.founder)
        let verifier = try XCTUnwrap(stage.verifier)
        let student = await identity("student:ada", displayName: "Ada")
        let created = try await createProposal(try roleRequest(subject: student), in: group, as: founder)
        let now = FixtureGroup.duringGenesis

        func attempt(_ evidence: IdentityLinkFreshAuthEvidence) async throws -> ValueType? {
            let approval = try await approvalJSON(created.proposal, by: founder, evidence: evidence)
            return try await group.set(
                keypath: GroupEntityContract.proposalApprove,
                value: decidePayload(created.proposalID, approval),
                requester: founder
            )
        }
        // Each answer needs a nonce of its own: one that was answered is used
        // up, whatever came of it.
        func fresh(_ performedAt: Date? = nil) async throws -> IdentityLinkFreshAuthEvidence {
            try await freshAuth(created.proposal, .approve, approver: founder, performedAt: performedAt)
        }

        let old = try await fresh(now.addingTimeInterval(-121))
        await assertGroupError(.refused("fresh_auth_stale"), "an assertion older than two minutes") {
            try await attempt(old)
        }
        let future = try await fresh(now.addingTimeInterval(1))
        await assertGroupError(.refused("fresh_auth_in_future"), "an assertion from the future") {
            try await attempt(future)
        }
        var undated = try await fresh()
        undated.performedAt = "i sted"
        await assertGroupError(.refused("fresh_auth_stale"), "an assertion with no readable time") {
            try await attempt(undated)
        }
        XCTAssertEqual(verifier.calls.count, 0)

        // In time, and the verifier says the passkey did not sign it.
        let refusedByVerifier = try await fresh(now.addingTimeInterval(-119))
        verifier.accepting = false
        await assertGroupError(.refused("fresh_auth_invalid"), "an assertion the verifier refuses") {
            try await attempt(refusedByVerifier)
        }
        verifier.accepting = true
        // The nonce that answer carried is spent: the same assertion again is
        // refused before the verifier is asked.
        await assertGroupError(.refused("fresh_auth_nonce_missing"), "the refused assertion again") {
            try await attempt(refusedByVerifier)
        }
        var forged = try await fresh(now.addingTimeInterval(-119))
        forged.signature = Data("ikke passkey".utf8)
        await assertGroupError(.refused("fresh_auth_invalid"), "an assertion with another signature") {
            try await attempt(forged)
        }
        XCTAssertEqual(try record(group, created).approvals, [])
        let journal = try await vaultJournalCount(stage)
        XCTAssertEqual(journal, .integer(1))

        // 119 seconds old and verified: accepted.
        let recent = try await fresh(now.addingTimeInterval(-119))
        guard case .object(let answer)? = try await attempt(recent) else {
            return XCTFail("the approval was not answered")
        }
        XCTAssertEqual(answer[Proposal.status], .string("signed"))
    }

    func testFreshAuthVerifierCanBeInstalledOnlyOnce() async throws {
        let stage = try await makeGroupStage()
        let (group, founder) = (stage.group, stage.founder)
        let installed = try XCTUnwrap(stage.verifier)
        let student = await identity("student:ada", displayName: "Ada")
        let created = try await createProposal(try roleRequest(subject: student), in: group, as: founder)

        // A module that tries to put its own verifier in after start: a
        // second host on the resolver, with adapters of its own.
        let late = StubFreshAuthVerifier()
        freshAuthVerifier = late
        do {
            _ = try await GroupEntityHost(
                testing: resolver,
                identityVault: vault,
                nodeOwner: nodeOwner,
                adapters: makeAdapters(custody: custody),
                clock: clock
            )
            XCTFail("a second host was attached")
        } catch let refused as GroupEntityRefused {
            XCTAssertEqual(refused.code, .hostAlreadyAttached)
        }
        // The first one still decides.
        installed.accepting = false
        await assertGroupError(.refused("fresh_auth_invalid"), "an approval the installed verifier refuses") {
            try await self.decide(created, in: group, as: founder)
        }
        XCTAssertEqual(late.calls.count, 0)
        XCTAssertEqual(installed.calls.count, 1)
    }

    // MARK: Expiry

    func testPendingProposalExpiresWhenPolicyOrStatusListMoved() async throws {
        let stage = try await makeGroupStage()
        let (group, founder) = (stage.group, stage.founder)
        let ada = await identity("student:ada", displayName: "Ada")
        let ola = await identity("student:ola", displayName: "Ola")
        let events = GroupTestFlowCollector()
        let feed = try await group.flow(requester: stage.founders[0])
        events.cancellable = feed.sink(receiveCompletion: { _ in }, receiveValue: { events.append($0) })

        // The status list moves. Two revocations are proposed against the
        // same list; when one is signed, the other would sign a list that is
        // no longer the next one.
        let adaRole = try await issueThroughGroup(stage, to: ada)
        let olaRole = try await issueThroughGroup(stage, to: ola)
        let revokeAda = try await createProposal(revokeRequest([adaRole]), in: group, as: founder)
        let revokeOla = try await createProposal(revokeRequest([olaRole]), in: group, as: founder)
        let revoked = try await decide(revokeAda, in: group, as: founder)
        XCTAssertEqual(revoked[Proposal.status], .string("signed"))
        XCTAssertEqual(revoked[Proposal.resultRef], .string("2"))
        var state = try await groupState(group, as: founder)
        XCTAssertEqual(state[GroupState.hasProposals], .bool(false))
        XCTAssertEqual(try record(group, revokeOla).status, .expired)
        XCTAssertEqual(try record(group, revokeOla).statusReason, "status_list_moved")
        await assertGroupError(.refused("proposal_expired"), "a decision on a revocation the list has moved past") {
            try await self.decide(revokeOla, in: group, as: founder)
        }
        let expiredEvent = try await awaitEvent(GroupEntityCell.proposalExpiredTopic, in: events)
        guard case .object(let expiredContent) = expiredEvent.content else {
            return XCTFail("the event carries no object")
        }
        XCTAssertEqual(expiredContent, [Proposal.proposalID: .string(revokeOla.proposalID)])

        // The policy moves. A role proposed under v1 is over when v2 is in
        // force, whoever has or has not approved it.
        let underV1 = try await createProposal(try roleRequest(subject: ola, role: TestRole.researcher), in: group, as: founder)
        let amendment = try await createProposal(amendRequest(templateID: OwnershipAgreement.oneAlone.templateID), in: group, as: founder)
        let adopted = try await decide(amendment, in: group, as: founder)
        XCTAssertEqual(adopted[Proposal.status], .string("signed"))
        XCTAssertEqual(adopted[Proposal.resultRef], .string("2"))
        let log = try await groupLog(group, as: founder)
        let logged = rows(log[Proposal.records]).first { $0[Proposal.proposalID] == .string(underV1.proposalID) }
        XCTAssertEqual(logged?[Proposal.status], .string("expired"))
        XCTAssertEqual(logged?[Proposal.statusReason], .string("policy_changed"))
        await assertGroupError(.refused("proposal_expired"), "a decision on a proposal made under the old policy") {
            try await self.decide(underV1, in: group, as: founder)
        }
        state = try await groupState(group, as: founder)
        XCTAssertEqual(state[GroupState.selectedTemplate], .string(OwnershipAgreement.oneAlone.templateID))
        XCTAssertEqual(rows(state[GroupState.agreement]).map { $0["requires"] }, [
            .string("én eier"), .string("én eier"),
        ])

        // Time runs out. A proposal lives seven days.
        let late = try await createProposal(try roleRequest(subject: ola, role: TestRole.supervisor), in: group, as: founder)
        clock.now = FixtureGroup.duringGenesis.addingTimeInterval(7 * 86_400 + 1)
        state = try await groupState(group, as: founder)
        XCTAssertEqual(state[GroupState.hasProposals], .bool(false))
        XCTAssertEqual(try record(group, late).status, .expired)
        XCTAssertEqual(try record(group, late).statusReason, "expired")
        await assertGroupError(.refused("proposal_expired"), "a decision after the proposal's time") {
            try await self.decide(late, in: group, as: founder)
        }

        // Nothing but the four accepted bundles reached the journal, and the
        // log's chain still verifies with the expiries in it.
        let journal = try await vaultJournalCount(stage)
        XCTAssertEqual(journal, .integer(5))
        XCTAssertTrue(group.currentLog.isIntact())
        XCTAssertEqual(group.currentLog.events.filter { $0.kind == GroupProposalEventKind.expired }.count, 3)
        // The expiries reach storage with the next mutation.
        let next = try await createProposal(try roleRequest(subject: ada, role: TestRole.researcher), in: group, as: founder)
        let awaited2 = try await storedLog(of: group)
        XCTAssertEqual(awaited2, group.currentLog)
        XCTAssertEqual(try record(group, next).status, .pending)
    }

    func testRevocationReachesTheStatusRegistryWithoutAHeartbeatTick() async throws {
        let stage = try await makeGroupStage()
        let (group, founder) = (stage.group, stage.founder)
        let student = await identity("student:ada", displayName: "Ada")
        let credentialID = try await issueThroughGroup(stage, to: student)
        guard case .string(let issuerDID)? = try await vaultState(stage.vault, as: stage.cellOwner)[VaultField.issuerDID] else {
            return XCTFail("the vault names no issuer")
        }
        var status = await CredentialStatusRegistry.shared.status(issuerDID: issuerDID, credentialID: credentialID)
        XCTAssertEqual(status, .valid)

        // The heartbeat is 300 s away. The node answers `revoked` as soon as
        // the owner's approval has been answered.
        XCTAssertEqual(GroupEntityHost.heartbeatInterval, 300)
        let revocation = try await createProposal(revokeRequest([credentialID]), in: group, as: founder)
        XCTAssertEqual(revocation.rule, .string(OwnershipAgreement.rolesRuleID))
        let decided = try await decide(revocation, in: group, as: founder)
        XCTAssertEqual(decided[Proposal.status], .string("signed"))
        status = await CredentialStatusRegistry.shared.status(issuerDID: issuerDID, credentialID: credentialID)
        XCTAssertEqual(status, .revoked)

        let state = try await groupState(group, as: founder)
        XCTAssertEqual(state[GroupState.rolesCount], .string("0 aktive, 1 trukket"))
        let role = try XCTUnwrap(rows(state[GroupState.roles]).first)
        XCTAssertEqual(role["id"], .string(credentialID))
        // When it was revoked, and by whom, from the vault's journal.
        let afterRevocation = try await vaultLedger(stage.vault, as: stage.cellOwner)
        let revokedOn = try Self.dayMonth(try XCTUnwrap(rows(afterRevocation[Ledger.journal]).last?["recordedAt"]))
        XCTAssertEqual(role["status"], .string("trukket \(revokedOn)"))
        XCTAssertEqual(role["statusCode"], .string("role.status.revoked-on"))
        guard case .string(let detail)? = role["detail"] else { return XCTFail("no detail") }
        XCTAssertTrue(detail.hasSuffix("trukket av \(founder.displayName)"), detail)
        XCTAssertEqual(role["revocable"], .bool(false))
        // A role that is revoked cannot be proposed revoked again.
        await assertGroupError(.refused("nothing_to_revoke"), "revoking a revoked role") {
            try await self.createProposal(self.revokeRequest([credentialID]), in: group, as: founder)
        }
    }

    // MARK: The log and storage

    func testProposalOrDecisionThatCannotBeStoredIsNotKept() async throws {
        let stage = try await makeGroupStage()
        let storage = try XCTUnwrap(front)
        let (group, founder) = (stage.group, stage.founder)
        let student = await identity("student:ada", displayName: "Ada")
        let roleValue = ValueType.object(try roleRequest(subject: student))
        let before = group.currentLog

        storage.dropWrites = true
        await assertGroupError(.persistenceUnavailable, "a proposal the log could not store") {
            try await group.set(keypath: GroupEntityContract.proposalCreate, value: roleValue, requester: founder)
        }
        XCTAssertEqual(group.currentLog, before)
        storage.dropWrites = false
        let awaited3 = try await storedLog(of: group)
        XCTAssertEqual(awaited3, before)

        // A decision that cannot be stored is not recorded, and nothing is
        // signed on the strength of it.
        let created = try await createProposal(try roleRequest(subject: student), in: group, as: founder)
        storage.dropWrites = true
        await assertGroupError(.persistenceUnavailable, "an approval the log could not store") {
            try await self.decide(created, in: group, as: founder)
        }
        XCTAssertEqual(try record(group, created).approvals, [])
        storage.dropWrites = false
        var journal = try await vaultJournalCount(stage)
        XCTAssertEqual(journal, .integer(1))

        // Storage answers again, and the owner's decision counts.
        let decided = try await decide(created, in: group, as: founder)
        XCTAssertEqual(decided[Proposal.status], .string("signed"))
        journal = try await vaultJournalCount(stage)
        XCTAssertEqual(journal, .integer(2))
        let awaited4 = try await storedLog(of: group)
        XCTAssertEqual(awaited4, group.currentLog)
    }

    // MARK: Reconcile

    func testPendingRecordSignedInVaultIsReconciled() async throws {
        let stage = try await makeGroupStage()
        let (group, founder) = (stage.group, stage.founder)
        let ada = await identity("student:ada", displayName: "Ada")
        let ola = await identity("student:ola", displayName: "Ola")

        // What a crash between the vault's store and the log's store leaves:
        // the vault has signed, and the stored log still says the proposal
        // waits. Here the vault is asked directly, as its owner.
        let first = try await createProposal(try roleRequest(subject: ada), in: group, as: founder)
        let second = try await createProposal(try roleRequest(subject: ola), in: group, as: founder)
        for created in [first, second] {
            let bundle = try await bundleJSON(created.proposal, approvedBy: [founder])
            _ = try await sign(
                bundleJSON: bundle, payloadJSON: try record(group, created).payloadJSON,
                in: stage.vault, as: stage.cellOwner
            )
        }
        let awaited5 = try await storedLog(of: group).records.map(\.status)
        XCTAssertEqual(awaited5, [.pending, .pending])

        // In the same process the owner approves one of them. The vault says
        // the proposal is used; its journal holds it, so the record is signed.
        let decided = try await decide(first, in: group, as: founder)
        XCTAssertEqual(decided[Proposal.status], .string("signed"))
        XCTAssertEqual(decided[Proposal.statusReason], .string("reconciled"))
        var journal = try await vaultJournalCount(stage)
        XCTAssertEqual(journal, .integer(3), "nothing was signed twice")

        // After a restart the other one is held against the journal before
        // anything is read.
        let restarted = try await restartGroup(stage)
        XCTAssertFalse(restarted.group === group)
        let admitted = await admit(founder, to: restarted.group)
        XCTAssertEqual(admitted, .signed)
        let state = try await groupState(restarted.group, as: founder)
        XCTAssertEqual(state[GroupState.phase], .string("ready"))
        XCTAssertEqual(state[GroupState.hasProposals], .bool(false))
        XCTAssertEqual(state[GroupState.rolesCount], .string("2 aktive"))
        let reconciled = try record(restarted.group, second)
        XCTAssertEqual(reconciled.status, .signed)
        XCTAssertEqual(reconciled.statusReason, "reconciled")
        XCTAssertEqual(restarted.group.currentLog.events.last?.kind, GroupProposalEventKind.signed)
        XCTAssertTrue(restarted.group.currentLog.isIntact())
        await assertGroupError(.refused("proposal_not_pending"), "a decision on a reconciled proposal") {
            try await self.decide(second, in: restarted.group, as: founder)
        }
        journal = try await vaultJournalCount(restarted)
        XCTAssertEqual(journal, .integer(3))
    }

    func testSignedRecordMissingFromVaultJournalRefuses() async throws {
        let stage = try await makeGroupStage()
        let (group, founder) = (stage.group, stage.founder)
        let student = await identity("student:ada", displayName: "Ada")
        let beforeTheRole = try XCTUnwrap(stage.vault.persistedSnapshotData)
        _ = try await issueThroughGroup(stage, to: student)
        let awaited6 = try await storedLog(of: group).records.map(\.status)
        XCTAssertEqual(awaited6, [.signed])

        // Someone with the disk puts back the vault's file from before the
        // role, and leaves the group's log. The old snapshot is complete and
        // verifies, so the vault itself starts ready.
        try await rewriteStoredSnapshot(of: stage.vault) { _ in beforeTheRole }
        let restarted = try await restartGroup(stage)
        let vault = try await vaultState(restarted.vault, as: restarted.cellOwner)
        XCTAssertEqual(vault[VaultField.phase], .string("ready"))
        XCTAssertEqual(vault[VaultField.journalCount], .integer(1))

        // The group's log knows of a signature the vault does not.
        let admitted = await admit(founder, to: restarted.group)
        XCTAssertEqual(admitted, .signed, "a founder named by the deployment file reads why")
        let state = try await groupState(restarted.group, as: founder)
        XCTAssertEqual(Set(state.keys), Self.groupRefusedFields)
        XCTAssertEqual(state[GroupState.phase], .string("refused"))
        XCTAssertEqual(state[GroupState.refusal], .string(GroupEntityRefusal.vaultBehindGroupLog.rawValue))

        let roleValue = ValueType.object(try roleRequest(subject: student, role: TestRole.researcher))
        await assertGroupError(.notReady(.vaultBehindGroupLog), "a proposal on a group whose vault is behind") {
            try await restarted.group.set(keypath: GroupEntityContract.proposalCreate, value: roleValue, requester: founder)
        }
        await assertGroupError(.notReady(.vaultBehindGroupLog), "the log of a group whose vault is behind") {
            try await restarted.group.get(keypath: GroupEntityContract.log, requester: founder)
        }
        let journal = try await vaultJournalCount(restarted)
        XCTAssertEqual(journal, .integer(1))
        let awaited7 = try await storedLog(of: restarted.group).records.map(\.status)
        XCTAssertEqual(awaited7, [.signed], "the log is left as it was")
    }

    /// A journal time as the group shows a day: dd.MM in Oslo.
    static func dayMonth(_ value: ValueType) throws -> String {
        guard case .string(let iso) = value, let date = GroupDefinition.date(iso) else {
            throw GroupEntityTestFailure(what: "not a time: \(value)")
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Europe/Oslo")
        formatter.dateFormat = "dd.MM"
        return formatter.string(from: date)
    }
}
