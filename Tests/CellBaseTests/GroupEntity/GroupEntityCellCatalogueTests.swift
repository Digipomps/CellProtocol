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

// The role catalogue comes from the definition and is then the owners' to
// change by decision. A holder reads their own credentials, and the host is
// told when a role is issued to a recipient it knows.
final class GroupEntityCellCatalogueTests: GroupEntityCellTestCase {
    /// Each role with its labels: one string is its label in nb-NO and en-US.
    private func catalogueRequest(_ roles: [(String, String)]) -> Object {
        catalogueRequest(roles.map { ($0.0, ["nb-NO": $0.1, "en-US": $0.1]) })
    }

    private func catalogueRequest(_ roles: [(String, [String: String])]) -> Object {
        [
            Proposal.mode: .string("closed"),
            Proposal.roles: .list(roles.map { role in
                .object(["id": .string(role.0), "labels": .object(role.1.mapValues { ValueType.string($0) })])
            }),
        ]
    }

    /// The definition's catalogue, labels as it has them, and one role more.
    private var widened: [(String, [String: String])] {
        guard case .closed(let roles) = FixtureGroup.roles else { return [] }
        return roles.map { ($0.id, $0.labels) } + [(TestRole.alumnus, ["nb-NO": "Alumnus", "en-US": "Alumnus"])]
    }

    private func catalogue(_ group: GroupEntityCell, as requester: Identity) async throws -> Object {
        let state = try await groupState(group, as: requester)
        guard case .object(let catalogue)? = state[GroupState.catalogue] else {
            throw GroupEntityTestFailure(what: "state carries no catalogue: \(state)")
        }
        return catalogue
    }

    private func proposeCatalogue(_ payload: Object, in group: GroupEntityCell, as requester: Identity) async throws -> CreatedProposal {
        let result = try await group.set(
            keypath: GroupEntityContract.cataloguePropose, value: .object(payload), requester: requester)
        return try created(from: result, "catalogue.propose")
    }

    func testTheOwnersChangeTheCatalogueByDecisionAndItHoldsAcrossARestart() async throws {
        var stage = try await makeGroupStage()
        let founder = stage.founder
        let ada = try await identity("student:ada")
        var current = try await catalogue(stage.group, as: founder)
        XCTAssertEqual(current["version"], .integer(0))
        XCTAssertEqual(current[Proposal.mode], .string("closed"))
        XCTAssertEqual(rows(current[Proposal.roles]).count, 3, "the definition's catalogue")

        // A role the catalogue does not give is refused.
        await assertGroupError(.invalidPayload("role_unknown"), "a role outside the catalogue") {
            try await self.createProposal(try self.roleRequest(subject: ada, role: TestRole.alumnus), in: stage.group, as: founder)
        }
        await assertGroupError(.refused("nothing_to_amend"), "the catalogue in force") {
            try await self.proposeCatalogue(
                self.catalogueRequest(Array(self.widened.prefix(3))), in: stage.group, as: founder)
        }

        // Proposed, nothing changes until the owners decide.
        let proposed = try await proposeCatalogue(catalogueRequest(widened), in: stage.group, as: founder)
        XCTAssertEqual(proposed.proposal.actionClass, OrganizationActionClass.policyAmend)
        XCTAssertEqual(proposed.proposal.organizationAnchorID, stage.definition.anchor.id + "#role-catalogue")
        // The group speaks nb-NO: the proposed catalogue's labels, never the
        // ids, with the fingerprint of the signed summary. What is signed is
        // the code with the ids.
        XCTAssertEqual(
            proposed.proposal.payloadSummary,
            OrganizationSummary(code: .catalogue, args: [
                "version": .text("1"),
                "roles": .list([TestRole.student, TestRole.researcher, TestRole.supervisor, TestRole.alumnus]),
            ]).encoded())
        XCTAssertEqual(
            proposed.summary,
            "Rollekatalog v1: Student, Forsker, Veileder, Alumnus. Ref. \(GroupLabels.fingerprint(proposed.proposal.payloadSummary)).")
        current = try await catalogue(stage.group, as: founder)
        XCTAssertEqual(current["version"], .integer(0))
        await assertGroupError(.invalidPayload("role_unknown"), "a role still outside the catalogue") {
            try await self.createProposal(try self.roleRequest(subject: ada, role: TestRole.alumnus), in: stage.group, as: founder)
        }
        let journal = try await vaultJournalCount(stage)

        let decided = try await decide(proposed, in: stage.group, as: founder)
        XCTAssertEqual(decided[Proposal.status], .string("signed"))
        XCTAssertEqual(decided[Proposal.resultRef], .string("1"))
        current = try await catalogue(stage.group, as: founder)
        XCTAssertEqual(current["version"], .integer(1))
        XCTAssertEqual(rows(current[Proposal.roles]).compactMap { row -> String? in
            if case .string(let id)? = row["id"] { return id }
            return nil
        }, [TestRole.student, TestRole.researcher, TestRole.supervisor, TestRole.alumnus])
        // The vault signed nothing for it.
        let after = try await vaultJournalCount(stage)
        XCTAssertEqual(after, journal)
        _ = try await createProposal(try roleRequest(subject: ada, role: TestRole.alumnus), in: stage.group, as: founder)

        // A new process verifies the decision again and keeps it.
        stage = try await restartGroup(stage)
        let readmitted = await admit(founder, to: stage.group)
        XCTAssertEqual(readmitted, .signed)
        let state = try await groupState(stage.group, as: founder)
        XCTAssertEqual(state[GroupState.phase], .string("ready"))
        current = try await catalogue(stage.group, as: founder)
        XCTAssertEqual(current["version"], .integer(1))

        // Open is a catalogue too.
        let open = try await proposeCatalogue([Proposal.mode: .string("open")], in: stage.group, as: founder)
        XCTAssertEqual(open.summary, "Rollekatalog v2: alle roller. Ref. \(GroupLabels.fingerprint(open.proposal.payloadSummary)).")
        _ = try await decide(open, in: stage.group, as: founder)
        current = try await catalogue(stage.group, as: founder)
        XCTAssertEqual(current[Proposal.mode], .string("open"))
        XCTAssertEqual(current["version"], .integer(2))
        _ = try await createProposal(try roleRequest(subject: ada, role: "zz9y8x7w6v5u"), in: stage.group, as: founder)
    }

    func testOfTwoCatalogueProposalsForOneVersionOnlyTheFirstDecidedApplies() async throws {
        let stage = try await makeGroupStage()
        let founder = stage.founder
        let wider = try await proposeCatalogue(catalogueRequest(widened), in: stage.group, as: founder)
        let narrower = try await proposeCatalogue(
            catalogueRequest([(TestRole.student, "Student")]), in: stage.group, as: founder)

        let first = try await decide(narrower, in: stage.group, as: founder)
        XCTAssertEqual(first[Proposal.status], .string("signed"))
        XCTAssertEqual(first[Proposal.resultRef], .string("1"))
        // The other was proposed over the catalogue the first replaced: it
        // expires at the next call, and is never applied over it.
        await assertGroupError(.refused("proposal_expired"), "a decision on the other proposal") {
            try await self.decide(wider, in: stage.group, as: founder)
        }
        let log = try await groupLog(stage.group, as: founder)
        let record = try XCTUnwrap(rows(log[Proposal.records]).first {
            $0[Proposal.proposalID] == .string(wider.proposalID)
        })
        XCTAssertEqual(record[Proposal.status], .string("expired"))
        XCTAssertEqual(record[Proposal.statusReason], .string("catalogue_changed"))
        let current = try await catalogue(stage.group, as: founder)
        XCTAssertEqual(current["version"], .integer(1))
        XCTAssertEqual(rows(current[Proposal.roles]).map { $0["id"] }, [.string(TestRole.student)])
        let ada = try await identity("student:ada")
        await assertGroupError(.invalidPayload("role_unknown"), "a role the first decision took out") {
            try await self.createProposal(try self.roleRequest(subject: ada, role: TestRole.researcher), in: stage.group, as: founder)
        }
    }

    func testACatalogueProposalIsTheOwnersAndMustBeACatalogue() async throws {
        let stage = try await makeGroupStage()
        let founder = stage.founder
        let cases: [(Object, String)] = [
            ([Proposal.mode: .string("half-open")], "mode_invalid"),
            ([Proposal.mode: .integer(1)], "mode_invalid"),
            ([Proposal.mode: .string("closed")], "roles_missing"),
            ([Proposal.roles: .list([.string(TestRole.student)])], "catalogue_invalid"),
            ([Proposal.mode: .string("open"), Proposal.roles: .list([])], "catalogue_invalid"),
            (catalogueRequest([(TestRole.student, "Student"), (TestRole.student, "Student igjen")]), "catalogue_invalid"),
            (catalogueRequest([(" student", "Student")]), "catalogue_invalid"),
            // One label for a whole role, the format before iteration 6.
            ([Proposal.mode: .string("closed"), Proposal.roles: .list([
                .object(["id": .string(TestRole.student), "label": .string("Student")]),
            ])], "catalogue_invalid"),
            // Labels are unique per language in a catalogue.
            (catalogueRequest([(TestRole.student, ["nb-NO": "Student"]), (TestRole.researcher, ["nb-NO": "STUDENT"])]),
             "role_label_duplicate"),
        ]
        for (payload, code) in cases {
            await assertGroupError(.invalidPayload(code), "catalogue.propose with \(payload)") {
                try await self.proposeCatalogue(payload, in: stage.group, as: founder)
            }
        }
        // Someone who is not an owner proposes nothing, whatever the payload.
        let stranger = try await identity("stranger:eve")
        do {
            _ = try await stage.group.set(
                keypath: GroupEntityContract.cataloguePropose, value: .object(catalogueRequest(widened)),
                requester: stranger)
            XCTFail("a stranger proposed a catalogue")
        } catch CellAuthorizationError.denied(let decision) {
            XCTAssertEqual(decision.reasonCode, "agreement_or_proof_required")
        }
        let log = try await storedLog(of: stage.group)
        XCTAssertFalse(log.records.contains {
            GroupEntityCell.isCatalogue($0.proposal, anchorID: stage.definition.anchor.id)
        }, "a refused catalogue proposal was recorded")
    }

    func testACatalogueThatDoesNotVerifyRefusesTheGroup() async throws {
        let stage = try await makeGroupStage()
        let founder = stage.founder
        let proposed = try await proposeCatalogue(catalogueRequest(widened), in: stage.group, as: founder)
        _ = try await decide(proposed, in: stage.group, as: founder)
        let held = try XCTUnwrap(stage.group.read { $0.catalogue })

        // Someone with the disk gives the group another catalogue under the
        // owners' approvals.
        var tampered = held
        tampered.payloadJSON = try CanonicalPayloadEncoder.data(for: GroupCataloguePayload(
            anchorID: stage.definition.anchor.id, version: 1,
            catalogue: .closed([GroupRole(id: "k1d4w7q0z3xe", labels: ["en-US": "Admin"])])))
        try await rewriteStoredGroupField(
            of: stage.group, "catalogueData", to: try JSONEncoder().encode(tampered).base64EncodedString())
        var restarted = try await restartGroup(stage)
        var admitted = await admit(founder, to: restarted.group)
        XCTAssertEqual(admitted, .signed)
        var state = try await groupState(restarted.group, as: founder)
        assertGroupRefused(state, .catalogueInvalid)

        // Approvals counted under a policy other than the one the proposal
        // names.
        var foreignPolicy = held
        var policy = try JSONDecoder().decode(GovernancePolicy.self, from: held.policyJSON)
        policy.version += 7
        foreignPolicy.policyJSON = try JSONEncoder().encode(policy)
        try await rewriteStoredGroupField(
            of: stage.group, "catalogueData", to: try JSONEncoder().encode(foreignPolicy).base64EncodedString())
        restarted = try await restartGroup(stage)
        admitted = await admit(founder, to: restarted.group)
        XCTAssertEqual(admitted, .signed)
        state = try await groupState(restarted.group, as: founder)
        assertGroupRefused(state, .catalogueInvalid)

        // Bytes that are not a catalogue at all.
        try await rewriteStoredGroupField(
            of: stage.group, "catalogueData", to: Data("ikke en katalog".utf8).base64EncodedString())
        restarted = try await restartGroup(stage)
        admitted = await admit(founder, to: restarted.group)
        XCTAssertEqual(admitted, .signed)
        state = try await groupState(restarted.group, as: founder)
        assertGroupRefused(state, .catalogueInvalid)

        // What the owners decided, put back, holds.
        try await rewriteStoredGroupField(
            of: stage.group, "catalogueData", to: try JSONEncoder().encode(held).base64EncodedString())
        restarted = try await restartGroup(stage)
        admitted = await admit(founder, to: restarted.group)
        XCTAssertEqual(admitted, .signed)
        state = try await groupState(restarted.group, as: founder)
        XCTAssertEqual(state[GroupState.phase], .string("ready"))
    }

    /// A catalogue decision for `anchorID`, internally whole: its proposal
    /// names `policy`, and `approver` approved it under that policy.
    private func catalogueDecision(
        under policy: GovernancePolicy,
        approvedBy approver: Identity,
        anchorID: String
    ) async throws -> GroupCatalogueState {
        let payloadJSON = try CanonicalPayloadEncoder.data(for: GroupCataloguePayload(
            anchorID: anchorID, version: 1, catalogue: .closed([GroupRole(id: "k1d4w7q0z3xe", labels: ["en-US": "Admin"])])))
        let audience = anchorID + GroupEntityCell.catalogueAudienceSuffix
        let now = clock.now
        let proposal = OrganizationActionProposal(
            organizationAnchorID: audience,
            policyHash: try policy.policyHash(),
            actionClass: OrganizationActionClass.policyAmend,
            payloadHash: GroupEntityCell.cataloguePayloadHash(payloadJSON),
            payloadSummary: "Rollekatalog: admin",
            audience: audience,
            createdAt: IdentityLinkProtocolService.iso8601(now.addingTimeInterval(-60)),
            expiresAt: IdentityLinkProtocolService.iso8601(now.addingTimeInterval(3_600)),
            nonce: Data(repeating: 7, count: 32),
            proposer: try descriptor(approver)
        )
        let approval = try await OrganizationApproval.signed(
            proposal: proposal,
            approver: approver,
            role: TestRole.owner,
            decision: .approve,
            freshAuthEvidence: evidence(challenge: Data(repeating: 1, count: 32), approver: approver),
            now: now
        )
        return GroupCatalogueState(
            version: 1,
            payloadJSON: payloadJSON,
            bundle: ApprovalBundle(proposal: proposal, approvals: [approval]),
            policyJSON: try JSONEncoder().encode(policy),
            appliedAt: IdentityLinkProtocolService.iso8601(now)
        )
    }

    func testACatalogueApprovedUnderAPolicyTheGroupNeverHadDoesNotVerify() async throws {
        let stage = try await makeGroupStage()
        let anchorID = stage.definition.anchor.id
        let view = await stage.group.vaultView(await stage.group.binding())
        let ledger = try XCTUnwrap(view.ledger)

        // Made the same way under the group's own policy by its owner, the
        // decision verifies: the construction is whole.
        let genuine = try await catalogueDecision(under: ledger.policy, approvedBy: stage.founder, anchorID: anchorID)
        XCTAssertTrue(GroupEntityCell.verify(genuine, ledger: ledger, definition: stage.definition))

        // Someone with the disk and a key of their own writes a policy that
        // names only that key, and approves a catalogue under it. Everything
        // in it agrees with everything else, and the evaluator accepts it.
        let intruder = try await identity("intruder:mallory")
        var foreign = ledger.policy
        for index in foreign.members.indices {
            foreign.members[index].identity = try descriptor(intruder)
        }
        let forged = try await catalogueDecision(under: foreign, approvedBy: intruder, anchorID: anchorID)
        let appliedAt = try XCTUnwrap(GroupDefinition.date(forged.appliedAt))
        XCTAssertNoThrow(try GovernancePolicyEvaluator.evaluate(policy: foreign, bundle: forged.bundle, now: appliedAt))
        // The policy is not one this group has had.
        XCTAssertFalse(GroupEntityCell.verify(forged, ledger: ledger, definition: stage.definition))
    }

    func testACatalogueRemovedOrPutBackFromBeforeRefusesTheGroup() async throws {
        let stage = try await makeGroupStage()
        let founder = stage.founder
        let first = try await proposeCatalogue(catalogueRequest(widened), in: stage.group, as: founder)
        _ = try await decide(first, in: stage.group, as: founder)
        let version1 = try XCTUnwrap(stage.group.read { $0.catalogue })
        let second = try await proposeCatalogue(catalogueRequest(Array(widened.prefix(2))), in: stage.group, as: founder)
        _ = try await decide(second, in: stage.group, as: founder)
        let version2 = try XCTUnwrap(stage.group.read { $0.catalogue })
        XCTAssertEqual(version2.version, 2)

        func restartedState() async throws -> Object {
            let restarted = try await restartGroup(stage)
            let admitted = await admit(founder, to: restarted.group)
            XCTAssertEqual(admitted, .signed)
            return try await groupState(restarted.group, as: founder)
        }

        // Someone with the disk removes the catalogue. The definition's
        // catalogue, which gives TestRole.supervisor again, is not taken in its place.
        try await rewriteStoredGroupField(of: stage.group, "catalogueData", to: nil)
        var state = try await restartedState()
        assertGroupRefused(state, .catalogueInvalid)

        // Or puts back the first decision, with its genuine approvals.
        try await rewriteStoredGroupField(
            of: stage.group, "catalogueData", to: try JSONEncoder().encode(version1).base64EncodedString())
        state = try await restartedState()
        assertGroupRefused(state, .catalogueInvalid)

        // The last decision, put back, holds.
        try await rewriteStoredGroupField(
            of: stage.group, "catalogueData", to: try JSONEncoder().encode(version2).base64EncodedString())
        state = try await restartedState()
        XCTAssertEqual(state[GroupState.phase], .string("ready"))
    }

    // MARK: credentials.mine

    func testCredentialsMineTellsWhyTheGroupIsRefusedOnlyToAFounder() async throws {
        let stage = try await makeGroupStage()
        let ada = try await identity("student:ada")
        _ = try await issueRoleThroughTheGroup(stage, to: ada)
        try await rewriteStoredGroupField(
            of: stage.group, "catalogueData", to: Data("ikke en katalog".utf8).base64EncodedString())
        let restarted = try await restartGroup(stage)

        await assertGroupError(.notReady(nil), "credentials.mine as a holder of a refused group") {
            try await restarted.group.get(keypath: GroupEntityContract.credentialsMine, requester: ada)
        }
        let stranger = try await identity("stranger:eve")
        await assertGroupError(.notReady(nil), "credentials.mine as a stranger to a refused group") {
            try await restarted.group.get(keypath: GroupEntityContract.credentialsMine, requester: stranger)
        }
        await assertGroupError(.notReady(.catalogueInvalid), "credentials.mine as a founder of a refused group") {
            try await restarted.group.get(keypath: GroupEntityContract.credentialsMine, requester: stage.founder)
        }
    }

    func testAHolderReadsTheirOwnCredentialsAndNobodyElses() async throws {
        let stage = try await makeGroupStage()
        let ada = try await identity("student:ada")
        let grace = try await identity("student:grace")
        let credentialID = try await issueRoleThroughTheGroup(stage, to: ada)

        func mine(_ requester: Identity) async throws -> [Object] {
            let value = try await stage.group.get(keypath: GroupEntityContract.credentialsMine, requester: requester)
            guard case .object(let object) = value else {
                throw GroupEntityTestFailure(what: "credentials.mine answered \(value)")
            }
            return rows(object[GroupEntityCell.CredentialField.credentials])
        }
        let adas = try await mine(ada)
        XCTAssertEqual(adas.count, 1)
        XCTAssertEqual(adas.first?[GroupEntityCell.CredentialField.id], .string(credentialID))
        XCTAssertEqual(adas.first?[GroupEntityCell.CredentialField.revoked], .bool(false))
        guard case .data(let json)? = adas.first?[GroupEntityCell.CredentialField.credentialJSON] else {
            return XCTFail("no credential bytes")
        }
        let credential = try XCTUnwrap(try JSONSerialization.jsonObject(with: json) as? [String: Any])
        XCTAssertEqual(credential["id"] as? String, credentialID)
        // Someone who holds nothing from the group and is not an owner gets
        // the answer a group that is not ready gives; an owner is told the
        // group holds nothing for them.
        await assertGroupError(.notReady(nil), "credentials.mine as someone who holds nothing") {
            try await mine(grace)
        }
        let founders = try await mine(stage.founder)
        XCTAssertEqual(founders, [])

        // Revoked, the holder sees that.
        let revoke = try await createProposal(revokeRequest([credentialID]), in: stage.group, as: stage.founder)
        _ = try await decide(revoke, in: stage.group, as: stage.founder)
        let again = try await mine(ada)
        XCTAssertEqual(again.first?[GroupEntityCell.CredentialField.revoked], .bool(true))
    }

    func testAStrangerCannotTellFromCredentialsMineWhetherTheGroupIsReady() async throws {
        let stage = try await makeGroupStage(create: false)
        let stranger = try await identity("stranger:eve")
        func answer(_ group: GroupEntityCell) async -> String {
            do {
                let value = try await group.get(keypath: GroupEntityContract.credentialsMine, requester: stranger)
                return "answered \(value)"
            } catch let error as GroupEntityCellError {
                return "refused \(error.reasonCode)"
            } catch {
                return "failed \(error)"
            }
        }
        let beforeGenesis = await answer(stage.group)
        XCTAssertEqual(beforeGenesis, "refused wrong_phase")

        try await createGroupThroughTheGroupCell(stage)
        let phase = try await groupState(stage.group, as: stage.founder)[GroupState.phase]
        XCTAssertEqual(phase, .string("ready"))
        let ready = await answer(stage.group)
        XCTAssertEqual(ready, beforeGenesis, "a stranger tells a ready group from one that is not")

        try await rewriteStoredGroupField(
            of: stage.group, "catalogueData", to: Data("ikke en katalog".utf8).base64EncodedString())
        let restarted = try await restartGroup(stage)
        await assertGroupError(.notReady(.catalogueInvalid), "the founder is told why") {
            try await restarted.group.get(keypath: GroupEntityContract.credentialsMine, requester: stage.founder)
        }
        let refused = await answer(restarted.group)
        XCTAssertEqual(refused, beforeGenesis, "a stranger tells a refused group from one that is not ready")
    }

    func testCredentialsMineAnswersNothingBeforeTheGroupExists() async throws {
        let stage = try await makeGroupStage(create: false)
        let ada = try await identity("student:ada")
        await assertGroupError(.notReady(nil), "credentials before genesis") {
            try await stage.group.get(keypath: GroupEntityContract.credentialsMine, requester: ada)
        }
    }

    // MARK: Delivery

    func testTheHostIsToldWhenARoleIsIssuedToARecipientItKnows() async throws {
        let student = try await identity("student:ola")
        recipientResolver = StubRecipientResolver(table: ["K7QX-2M": try descriptor(student)])
        let recorder = RecordingCredentialDelivery()
        delivery = recorder
        let stage = try await makeGroupStage()
        var request = try roleRequest(subject: student)
        request[Proposal.subject] = nil
        request[Proposal.recipient] = .string("K7QX-2M")
        let created = try await createProposal(request, in: stage.group, as: stage.founder)
        XCTAssertEqual(recorder.notices, [], "nothing is told before the role is signed")
        let decided = try await decide(created, in: stage.group, as: stage.founder)
        guard case .string(let credentialID)? = decided[Proposal.resultRef] else {
            return XCTFail("no credential: \(decided)")
        }
        XCTAssertEqual(recorder.notices, [GroupCredentialNotice(
            anchor: stage.definition.anchor,
            groupEndpoint: FixtureGroup.endpoint,
            credentialID: credentialID,
            credentialType: stage.definition.credentialType,
            recipient: try descriptor(student)
        )])

        // A role given by descriptor is told to the host too, for its holder.
        let ada = try await identity("student:ada")
        _ = try await issueRoleThroughTheGroup(stage, to: ada)
        XCTAssertEqual(recorder.notices.count, 2)
        XCTAssertEqual(recorder.notices.last?.recipient, try descriptor(ada))
    }
}
