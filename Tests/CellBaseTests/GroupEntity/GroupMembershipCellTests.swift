// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
import CellBaseTestSupport
@_spi(Testing) @_spi(CellRuntimeRecovery) @testable import CellBase

// PDD informasjonssystemer-gruppeentitet, iteration 6, I6-4.
// purpose://candidate.informasjonssystemer-gruppeentitet.access-in-agreement
//
// test.ge.access-in-agreement (Swift):
//   a moderator gets into the membership cell and not into the group cell
//                                    testAModeratorGetsIntoTheMembershipCellAndNotIntoTheGroupCell
//   a stranger, the cell owner and the node owner are refused
//                                    testNobodyElseGetsIntoTheMembershipCell
//   no access outside the condition and the owner proof (no Agreement)
//                                    testNoKeyIsReachedWithoutAnAgreement
//   a role shows the grants of the Agreements that accept it, read from
//   advertise().contractTemplate of both cells
//                                    testWhatARoleReachesIsTheGrantsOfTheAgreementsThatAcceptIt
//   the group cell stays owners only, its template unchanged
//                                    testTheGroupCellTemplateIsUnchanged
//   one log, one vault             testAModeratorAdmitsAMemberThroughTheGroupsLogAndVault
//   only membership.*              testAModeratorReachesNoOtherActionClass
//   removed moderator              testAModeratorRemovedByAnAmendmentIsRefusedAtTheNextCall
//   a group without a membership rule lets nobody in
//                                    testAGroupWithoutAMembershipRuleLetsNobodyIn
//   condition verdicts (the interop fixture holds the same)
//                                    testTheConditionFollowsThePolicyOnly
// «Mine roller» (label myRole, key state): a holder reads its own roles, no
// moderator key; a stranger, the owners' proof and a moderator without a
// credential read nothing
//                                    testAHolderReadsOnlyItsOwnRolesThroughTheMembershipCell
//                                    testMineRollerReadsTheMembershipCellByTheLabelMyRole
// test.mod.scope-negative (medlemsbevis PDD): the credential a moderator
// gets signed has the policy's member role and nothing else
//                                    testAModeratorCanOnlyAdmitWithTheMemberRole

extension GroupEntityCellTestCase {
    typealias MembershipKeys = GroupMembershipContract

    /// The membership cell the host registered for the stage's group.
    func membershipCell(_ stage: GroupStage, file: StaticString = #filePath, line: UInt = #line) async throws -> GroupMembershipCell {
        let entry = try XCTUnwrap(resolver.groupTable.entry(for: stage.definition.anchor), file: file, line: line)
        let uuid = try XCTUnwrap(entry.state.membershipCellUUID, "no membership cell was recorded", file: file, line: line)
        let live = await resolver.liveNamedCell(named: stage.definition.names.membership)
        let cell = try XCTUnwrap(live as? GroupMembershipCell, "no membership cell under its name", file: file, line: line)
        XCTAssertEqual(cell.uuid, uuid, file: file, line: line)
        return cell
    }

    static var moderatorGrants: [(keypath: String, permission: String)] {
        GroupMembershipCell.implementedReadKeys.map { ($0, "r---") }
            + GroupMembershipCell.implementedWriteKeys.map { ($0, "-w--") }
    }

    /// A request for a contract on the membership cell with exactly `grants`.
    func moderatorRequest(
        for cell: GroupMembershipCell,
        grants: [(keypath: String, permission: String)] = GroupEntityCellTestCase.moderatorGrants
    ) -> Agreement {
        let request = Agreement(owner: cell.storedOwnerIdentity)
        request.name = "Moderator of the group"
        request.grants = grants.map { Grant(keypath: $0.keypath, permission: $0.permission) }
        request.conditions = [GroupMembershipCell.admissionCondition]
        request.duration = 60 * 60
        return request
    }

    func admitToMembership(
        _ identity: Identity, to cell: GroupMembershipCell,
        grants: [(keypath: String, permission: String)] = GroupEntityCellTestCase.moderatorGrants
    ) async -> AgreementState {
        await cell.addAgreement(moderatorRequest(for: cell, grants: grants), for: identity)
    }

    /// The policy in force, as the vault holds it.
    func currentPolicy(_ stage: GroupStage) async throws -> GovernancePolicy {
        let ledger = try await vaultLedger(stage.vault, as: stage.cellOwner)
        guard case .data(let json)? = ledger[OrganizationVaultCell.LedgerField.policyJSON] else {
            throw GroupEntityTestFailure(what: "the ledger holds no policy")
        }
        return try JSONDecoder().decode(GovernancePolicy.self, from: json)
    }

    /// The next version of the policy in force with the same owners and
    /// template, and `moderators` admitting members with the member role.
    func moderatedPolicy(_ stage: GroupStage, moderators: [Identity]) async throws -> GovernancePolicy {
        let current = try await currentPolicy(stage)
        let templateID = try XCTUnwrap(GroupEntityCell.templateID(of: current))
        let agreement = try XCTUnwrap(OwnershipAgreement.templates.first { $0.templateID == templateID })
        var since: [String: String] = [:]
        for member in current.members {
            since[member.identity.uuid] = member.validFrom
        }
        return try GovernancePolicy.ownerGroup(
            policyID: current.policyID, version: current.version + 1, previousPolicyHash: try current.policyHash(),
            owners: current.owners, agreement: agreement, ownerRoleID: current.ownerRoleID,
            moderatorRoleID: TestRole.moderator, memberRoleID: TestRole.member,
            evidence: current.evidence.filter { $0.kind != OwnershipAgreement.evidenceKind },
            validFrom: IdentityLinkProtocolService.iso8601(clock.now), ownerValidFrom: since,
            moderators: try moderators.map(descriptor), admitsMembers: true)
    }

    /// Has the vault adopt `next`, approved by every founder in the owner
    /// role of the policy in force.
    func amendThroughTheVault(_ stage: GroupStage, to next: GovernancePolicy) async throws {
        let current = try await currentPolicy(stage)
        let proposed = try await propose(
            try amendmentPayload(next: next, proposer: stage.founder), in: stage.vault, as: stage.cellOwner)
        var approvals: [OrganizationApproval] = []
        for founder in stage.founders {
            approvals.append(try await OrganizationApproval.signed(
                proposal: proposed.proposal, approver: founder, role: current.ownerRoleID,
                decision: .approve, now: clock.now))
        }
        let bundle = try JSONEncoder().encode(ApprovalBundle(proposal: proposed.proposal, approvals: approvals))
        _ = try await sign(bundleJSON: bundle, payloadJSON: proposed.payloadJSON, in: stage.vault, as: stage.cellOwner)
    }

    /// A ready group whose policy names `moderators` (one, by default) and
    /// a member role. Returns the stage, the moderator and the membership
    /// cell.
    func makeModeratedStage(
        founderNames: [String] = ["kjetil"],
        otherModerators: [Identity] = []
    ) async throws -> (stage: GroupStage, moderator: Identity, cell: GroupMembershipCell) {
        let stage = try await makeGroupStage(founderNames: founderNames)
        let moderator = await identity("moderator:mia", displayName: "Mia Moderator")
        try await amendThroughTheVault(
            stage, to: try await moderatedPolicy(stage, moderators: [moderator] + otherModerators))
        return (stage, moderator, try await membershipCell(stage))
    }

    func admitPayload(_ subject: Identity, validUntil: String = "2027-06-30T00:00:00Z") throws -> Object {
        [Proposal.subject: descriptorObject(try descriptor(subject)), Proposal.validUntil: .string(validUntil)]
    }

    /// Calls `admit.propose` on the membership cell and decodes the answer.
    func proposeAdmission(
        _ subject: Identity, in cell: GroupMembershipCell, as requester: Identity
    ) async throws -> CreatedProposal {
        let result = try await cell.set(
            keypath: MembershipKeys.admitPropose, value: .object(try admitPayload(subject)), requester: requester)
        return try created(from: result, "admit.propose")
    }

    /// The approver decides on a membership proposal through the membership
    /// cell: a nonce from its `proposal.challenge`, an approval signed in
    /// `role` with fresh authentication over it, and its `proposal.approve`
    /// or `proposal.reject`.
    @discardableResult
    func decideInMembership(
        _ created: CreatedProposal,
        in cell: GroupMembershipCell,
        as approver: Identity,
        role: OrganizationRole = TestRole.moderator,
        _ decision: OrganizationApprovalDecision = .approve
    ) async throws -> Object {
        let issued = try await cell.set(
            keypath: MembershipKeys.proposalChallenge,
            value: .object([Proposal.proposalID: .string(created.proposalID), Proposal.decision: .string(decision.rawValue)]),
            requester: approver)
        guard case .object(let object)? = issued, case .data(let challenge)? = object[Proposal.challenge] else {
            throw GroupEntityTestFailure(what: "proposal.challenge answered no challenge: \(String(describing: issued))")
        }
        let approval = try await approvalJSON(
            created.proposal, by: approver, decision,
            evidence: evidence(challenge: challenge, approver: approver), role: role)
        let answer = try await cell.set(
            keypath: decision == .approve ? MembershipKeys.proposalApprove : MembershipKeys.proposalReject,
            value: decidePayload(created.proposalID, approval),
            requester: approver)
        guard case .object(let result)? = answer else {
            throw GroupEntityTestFailure(what: "the decision was not answered: \(String(describing: answer))")
        }
        return result
    }

    /// Admits `subject` as a member through the membership cell, proposed
    /// and approved by `moderator`. Returns the credential id.
    @discardableResult
    func admitMemberThroughTheMembershipCell(
        _ subject: Identity, in cell: GroupMembershipCell, by moderator: Identity
    ) async throws -> String {
        let created = try await proposeAdmission(subject, in: cell, as: moderator)
        let result = try await decideInMembership(created, in: cell, as: moderator)
        guard result[Proposal.status] == .string("signed"), case .string(let id)? = result[Proposal.resultRef] else {
            throw GroupEntityTestFailure(what: "the membership was not signed: \(result)")
        }
        return id
    }

    /// The credentials the vault has signed, by id.
    func signedCredentials(_ stage: GroupStage) async throws -> [String: VCClaim] {
        let ledger = try await vaultLedger(stage.vault, as: stage.cellOwner)
        var found: [String: VCClaim] = [:]
        for row in rows(ledger[OrganizationVaultCell.LedgerField.credentials]) {
            guard case .data(let json)? = row[OrganizationVaultCell.LedgerField.credentialJSON] else { continue }
            let credential = try JSONDecoder().decode(VCClaim.self, from: json)
            found[credential.id] = credential
        }
        return found
    }

    /// Whatever a membership call is refused with, as a code: the
    /// authorization decision's, the group cell's, or `denied`.
    func membershipRefusal(_ body: () async throws -> ValueType?) async -> String? {
        do {
            let answer = try await body()
            if answer == .string("denied") { return "denied" }
            return nil
        } catch CellAuthorizationError.denied(let decision) {
            return decision.reasonCode ?? "denied"
        } catch let error as GroupEntityCellError {
            return error.reasonCode
        } catch {
            return "error: \(error)"
        }
    }
}

final class GroupMembershipCellTests: GroupEntityCellTestCase {
    // MARK: The cell and its template

    func testTheHostRegistersTheMembershipCellBesideTheGroupCell() async throws {
        let stage = try await makeGroupStage()
        let cell = try await membershipCell(stage)
        // Same owner identity as the group cell (design decision 2), its own
        // uuid, under the name derived from the group cell's.
        XCTAssertEqual(cell.storedOwnerIdentity.uuid, stage.group.storedOwnerIdentity.uuid)
        XCTAssertEqual(
            cell.storedOwnerIdentity.signingPublicKeyFingerprint, stage.group.storedOwnerIdentity.signingPublicKeyFingerprint)
        XCTAssertNotEqual(cell.uuid, stage.group.uuid)
        XCTAssertNotEqual(cell.uuid, stage.vault.uuid)
        XCTAssertEqual(stage.definition.names.membership, stage.definition.names.group + "-membership")
        let resolved = try await resolver.cellAtEndpoint(
            endpoint: stage.definition.names.membershipEndpoint, requester: stage.cellOwner)
        XCTAssertTrue(resolved === cell)
        // A second registration changes nothing.
        let again = try await host.registerGroupCell(stage.definition, plan: .create)
        XCTAssertTrue(again.cell === stage.group)
        let still = try await membershipCell(stage)
        XCTAssertTrue(still === cell)
        // Once set in a table, the membership cell stays.
        XCTAssertThrowsError(try host.update(stage.definition.anchor) { $0.membershipCellUUID = UUID().uuidString })
    }

    func testTheTemplateGrantsOnlyTheMembershipKeys() async throws {
        let stage = try await makeGroupStage()
        let cell = try await membershipCell(stage)
        let template = try await cell.advertise(for: stage.cellOwner).agreementTemplate
        let grants = Set(template.grants.map { "\($0.keypath):\($0.permission.permissionString)" })
        XCTAssertEqual(grants, [
            "proposals.mine:r---", "state:r---",
            "admit.propose:-w--", "revoke.propose:-w--",
            "proposal.challenge:-w--", "proposal.approve:-w--", "proposal.reject:-w--",
        ])
        XCTAssertEqual(cell.agreementAdmissionPolicy, .automaticWhenConditionsMet)
        let conditions = template.conditions.compactMap { $0 as? LookupCondition }
        XCTAssertEqual(conditions.count, template.conditions.count)
        XCTAssertEqual(conditions.map(\.keypath), ["target.admission.agreement"])
        // Nothing of the group cell's: no log, genesis, roles, owners,
        // agreement or catalogue key. The names it shares with the group
        // cell are exactly these four: the three decision keys, and `state`,
        // which here is the holder's own roles (the state of
        // credentials.mine) and not the group's state. It keeps the name
        // because a surface reads a cell's state as `<label>.state.…`
        // (`group.state.…`, `myRole.state.…`). Any other grant that bears a
        // group cell key's name fails here, and any added grant fails the
        // exact set above.
        let groupKeys = Set(GroupEntityContract.readKeys + GroupEntityContract.writeKeys)
        XCTAssertEqual(Set(template.grants.map(\.keypath)).intersection(groupKeys), [
            GroupEntityContract.proposalChallenge, GroupEntityContract.proposalApprove, GroupEntityContract.proposalReject,
            GroupMembershipContract.state,
        ])
        XCTAssertEqual(GroupMembershipContract.actionClasses, OrganizationActionClass.membershipActions)
    }

    func testTheGroupCellTemplateIsUnchanged() async throws {
        let (stage, _, _) = try await makeModeratedStage()
        let template = try await stage.group.advertise(for: stage.cellOwner).agreementTemplate
        let grants = Set(template.grants.map { "\($0.keypath):\($0.permission.permissionString)" })
        let expected = Set(GroupEntityCellTestCase.ownerGrants.map { "\($0.keypath):\($0.permission)" })
        XCTAssertEqual(grants, expected)
        XCTAssertEqual(template.conditions.compactMap { ($0 as? LookupCondition)?.keypath }, ["target.admission.admitted"])
        XCTAssertFalse(grants.contains { $0.hasPrefix("admit.") || $0.hasPrefix("revoke.") || $0.hasPrefix("proposals.") })
    }

    // MARK: Who gets in

    func testAModeratorGetsIntoTheMembershipCellAndNotIntoTheGroupCell() async throws {
        let (stage, moderator, cell) = try await makeModeratedStage()
        let probe = try await cell.get(keypath: MembershipKeys.admission, requester: moderator)
        XCTAssertEqual(probe, .bool(true))
        let admitted = await admitToMembership(moderator, to: cell)
        XCTAssertEqual(admitted, .signed)
        let mine = try await cell.get(keypath: MembershipKeys.proposalsMine, requester: moderator)
        XCTAssertEqual(mine, .object([Proposal.records: .list([])]))

        // The group cell does not let the moderator in.
        let groupProbe = try await stage.group.get(keypath: GroupEntityContract.admission, requester: moderator)
        XCTAssertEqual(groupProbe, .bool(false))
        let toGroup = await admit(moderator, to: stage.group)
        XCTAssertNotEqual(toGroup, .signed)
        await assertDenied("group state read by the moderator") {
            try await stage.group.get(keypath: GroupEntityContract.state, requester: moderator)
        }
        let refused = await membershipRefusal {
            try await stage.group.set(
                keypath: GroupEntityContract.proposalCreate,
                value: .object(self.roleRequest(subject: moderator, role: TestRole.student)), requester: moderator)
        }
        XCTAssertNotNil(refused)

        // An owner is named by the membership rule too ("one moderator, or
        // one owner") and gets into both cells.
        let ownerProbe = try await cell.get(keypath: MembershipKeys.admission, requester: stage.founder)
        XCTAssertEqual(ownerProbe, .bool(true))
    }

    func testNobodyElseGetsIntoTheMembershipCell() async throws {
        let (stage, moderator, cell) = try await makeModeratedStage()
        let stranger = await identity("stranger", displayName: "En fremmed")
        let student = await identity("student:ada", displayName: "Ada Student")
        let moderatorAdmitted = await admitToMembership(moderator, to: cell)
        XCTAssertEqual(moderatorAdmitted, .signed)
        try await admitMemberThroughTheMembershipCell(student, in: cell, by: moderator)
        for (who, requester) in [
            ("a stranger", stranger), ("a member", student),
            ("the cell owner", stage.cellOwner), ("the node owner", stage.nodeOwner),
        ] {
            let probe = try await cell.get(keypath: MembershipKeys.admission, requester: requester)
            XCTAssertEqual(probe, .bool(false), who)
            let state = await admitToMembership(requester, to: cell)
            // A member holds a credential the group issued to its key: the
            // template's condition lets it sign, for its own roles
            // («Mine roller»). It reaches no moderator key below.
            if requester === student {
                XCTAssertEqual(state, .signed, who)
            } else {
                XCTAssertNotEqual(state, .signed, who)
            }
            for key in GroupMembershipContract.writeKeys {
                let code = await membershipRefusal {
                    try await cell.set(keypath: key, value: .object(try self.admitPayload(student)), requester: requester)
                }
                XCTAssertNotNil(code, "\(who) reached \(key)")
            }
            let read = await membershipRefusal {
                try await cell.get(keypath: MembershipKeys.proposalsMine, requester: requester)
            }
            XCTAssertNotNil(read, "\(who) read proposals.mine")
        }
        // A label is no key: someone named as the moderator is not let in.
        let namesake = await identity("namesake", displayName: "Mia Moderator")
        let namesakeProbe = try await cell.get(keypath: MembershipKeys.admission, requester: namesake)
        XCTAssertEqual(namesakeProbe, .bool(false))
    }

    func testNoKeyIsReachedWithoutAnAgreement() async throws {
        let (stage, moderator, cell) = try await makeModeratedStage()
        let student = await identity("student:ada", displayName: "Ada Student")
        // The moderator meets the condition, but has signed no Agreement:
        // nothing but the open probe answers.
        for key in GroupMembershipContract.writeKeys {
            let code = await membershipRefusal {
                try await cell.set(keypath: key, value: .object(try self.admitPayload(student)), requester: moderator)
            }
            XCTAssertNotNil(code, "\(key) reached without an Agreement")
        }
        let read = await membershipRefusal {
            try await cell.get(keypath: MembershipKeys.proposalsMine, requester: moderator)
        }
        XCTAssertNotNil(read)
        // The cell owner's own proof opens no key either.
        for key in GroupMembershipContract.writeKeys {
            let code = await membershipRefusal {
                try await cell.set(keypath: key, value: .object(try self.admitPayload(student)), requester: stage.cellOwner)
            }
            XCTAssertNotNil(code, "\(key) reached on owner proof")
        }
        let ownerRead = await membershipRefusal {
            try await cell.get(keypath: MembershipKeys.proposalsMine, requester: stage.cellOwner)
        }
        XCTAssertNotNil(ownerRead)
        // A grant the Agreement does not hold is not reached.
        let awaited1 = await admitToMembership(
            moderator, to: cell, grants: [(MembershipKeys.proposalsMine, "r---")])
        XCTAssertEqual(awaited1, .signed)
        let narrow = await membershipRefusal {
            try await cell.set(
                keypath: MembershipKeys.admitPropose, value: .object(try self.admitPayload(student)), requester: moderator)
        }
        XCTAssertEqual(narrow, "agreement_or_proof_required")
        let journal = try await vaultJournalCount(stage)
        XCTAssertEqual(journal, .integer(2), "a refused call had the vault sign")
    }

    func testAGroupWithoutAMembershipRuleLetsNobodyIn() async throws {
        let stage = try await makeGroupStage()
        let cell = try await membershipCell(stage)
        // The genesis policy is the owners' only: no rule names
        // membership.*, so even an owner is not let in.
        let probe = try await cell.get(keypath: MembershipKeys.admission, requester: stage.founder)
        XCTAssertEqual(probe, .bool(false))
        let state = await admitToMembership(stage.founder, to: cell)
        XCTAssertNotEqual(state, .signed)
        // The owner gets into the group cell as before.
        let groupProbe = try await stage.group.get(keypath: GroupEntityContract.admission, requester: stage.founder)
        XCTAssertEqual(groupProbe, .bool(true))
    }

    func testWhatARoleReachesIsTheGrantsOfTheAgreementsThatAcceptIt() async throws {
        let (stage, moderator, cell) = try await makeModeratedStage()
        let policy = try await currentPolicy(stage)
        let groupTemplate = try await stage.group.advertise(for: stage.cellOwner).agreementTemplate
        let membershipTemplate = try await cell.advertise(for: stage.cellOwner).agreementTemplate
        func grants(_ template: Agreement) -> Set<String> {
            Set(template.grants.map { "\($0.keypath):\($0.permission.permissionString)" })
        }
        // What a role holder reaches is the union of the grants of the
        // templates whose condition accepts them, and nothing else. The
        // conditions are the cells' own answers.
        func reached(_ holder: Identity) async throws -> Set<String> {
            var found = Set<String>()
            let accepts = [
                (try await stage.group.get(keypath: GroupEntityContract.admission, requester: holder), groupTemplate),
                (try await cell.get(keypath: MembershipKeys.admission, requester: holder), membershipTemplate),
            ]
            for (answer, template) in accepts where answer == .bool(true) {
                found.formUnion(grants(template))
            }
            return found
        }
        // The membership template's condition also lets a holder of a
        // credential the group issued sign, for `state`; the moderator
        // keys ask `admission.admitted` again at every call
        // (testAHolderReadsOnlyItsOwnRolesThroughTheMembershipCell).
        let moderatorProbe = try await cell.get(keypath: MembershipKeys.admissionAgreement, requester: moderator)
        XCTAssertEqual(moderatorProbe, .bool(true))
        let byModerator = try await reached(moderator)
        XCTAssertEqual(byModerator, grants(membershipTemplate))
        let byOwner = try await reached(stage.founder)
        XCTAssertEqual(byOwner, grants(groupTemplate).union(grants(membershipTemplate)))
        let stranger = await identity("stranger", displayName: "En fremmed")
        let byStranger = try await reached(stranger)
        XCTAssertEqual(byStranger, [])
        // The roles the condition accepts are the ones the policy's rules
        // for membership.* name; the owner role is one of them, the member
        // role is not.
        XCTAssertEqual(policy.membershipCellRoles, [policy.ownerRoleID, TestRole.moderator])
        XCTAssertFalse(policy.membershipCellRoles.contains(TestRole.member))
        // Every grant the moderator holds is one the Agreement it signed
        // carries, and every one of them answers.
        let awaited2 = await admitToMembership(moderator, to: cell)
        XCTAssertEqual(awaited2, .signed)
        let signedGrants = Set(GroupEntityCellTestCase.moderatorGrants.map { "\($0.keypath):\($0.permission)" })
        XCTAssertEqual(signedGrants, grants(membershipTemplate))
    }

    // MARK: One log, one vault

    func testAModeratorAdmitsAMemberThroughTheGroupsLogAndVault() async throws {
        let (stage, moderator, cell) = try await makeModeratedStage()
        let awaited3 = await admitToMembership(moderator, to: cell)
        XCTAssertEqual(awaited3, .signed)
        let student = await identity("student:ada", displayName: "Ada Student")
        let created = try await proposeAdmission(student, in: cell, as: moderator)
        XCTAssertEqual(created.proposal.actionClass, OrganizationActionClass.membershipAdmit)
        XCTAssertEqual(created.proposal.proposer, try descriptor(moderator))

        // The proposal waits in the group cell's log, which the owners read.
        guard case .object(let mine) = try await cell.get(keypath: MembershipKeys.proposalsMine, requester: moderator) else {
            return XCTFail("proposals.mine is not an object")
        }
        let waiting = rows(mine[Proposal.records])
        XCTAssertEqual(waiting.count, 1)
        XCTAssertEqual(waiting.first?[Proposal.proposalID], .string(created.proposalID))
        XCTAssertEqual(waiting.first?[Proposal.kind], .string(OrganizationActionClass.membershipAdmit))
        // Nobody else's: the owner has none of their own.
        let awaited4 = await admitToMembership(stage.founder, to: cell)
        XCTAssertEqual(awaited4, .signed)
        guard case .object(let ownersOwn) = try await cell.get(
            keypath: MembershipKeys.proposalsMine, requester: stage.founder) else {
            return XCTFail("proposals.mine is not an object")
        }
        XCTAssertEqual(rows(ownersOwn[Proposal.records]).count, 0)
        let log = try await storedLog(of: stage.group)
        XCTAssertEqual(log.records.map(\.proposal.proposalID), [created.proposalID])
        // The owners see it as an admission, by its own title, and the
        // journal line says what it is about: never as a policy change.
        let messages = stage.definition.messages
        let ownerState = try await groupState(stage.group, as: stage.founder)
        let row = try XCTUnwrap(rows(ownerState[GroupState.proposals]).first { $0["id"] == .string(created.proposalID) })
        XCTAssertEqual(row["title"], .string(messages.sentence(.proposalTitleMembershipAdmit)))
        XCTAssertEqual(row["titleCode"], .string(GroupMessageCode.proposalTitleMembershipAdmit.rawValue))
        guard case .string(let line)? = rows(ownerState[GroupState.journal]).last?["what"] else {
            return XCTFail("no journal line for the admission")
        }
        XCTAssertFalse(line.contains(messages.sentence(.proposalTitlePolicyAmend)), line)
        XCTAssertFalse(line.contains(messages.sentence(.proposalTitleMembershipAdmit)), line)
        XCTAssertTrue(line.hasPrefix(messages.sentence(.journalCreated, ["summary": ""])), line)
        XCTAssertGreaterThan(line.count, messages.sentence(.journalCreated, ["summary": ""]).count + 10, line)

        // One moderator is enough under the membership rule, and the
        // group's vault signs.
        let decided = try await decideInMembership(created, in: cell, as: moderator)
        XCTAssertEqual(decided[Proposal.status], .string("signed"))
        guard case .string(let credentialID)? = decided[Proposal.resultRef] else {
            return XCTFail("no credential id: \(decided)")
        }
        let signed = try await signedCredentials(stage)
        let credential = try XCTUnwrap(signed[credentialID])
        XCTAssertEqual(
            credential.credentialSubject[OrganizationRoleCredential.Field.role], .string(TestRole.member.rawValue))
        XCTAssertEqual(
            credential.credentialSubject[OrganizationRoleCredential.Field.admittedVia],
            .string(OrganizationRoleCredential.AdmissionRoute.moderator.rawValue))
        let after = try await storedLog(of: stage.group)
        XCTAssertEqual(after.records.first?.status, .signed)
        XCTAssertTrue(after.isIntact())
        let groupLog = try await groupLog(stage.group, as: stage.founder)
        XCTAssertFalse(rows(groupLog[Proposal.records]).isEmpty)

        // The membership is revoked the same way.
        let revoke = try await cell.set(
            keypath: MembershipKeys.revokePropose,
            value: .object([Proposal.credentialIDs: .list([.string(credentialID)])]), requester: moderator)
        let revocation = try self.created(from: revoke, "revoke.propose")
        XCTAssertEqual(revocation.proposal.actionClass, OrganizationActionClass.membershipRevoke)
        let revoked = try await decideInMembership(revocation, in: cell, as: moderator)
        XCTAssertEqual(revoked[Proposal.status], .string("signed"))
        let ledger = try await vaultLedger(stage.vault, as: stage.cellOwner)
        XCTAssertEqual(ledger[OrganizationVaultCell.LedgerField.revokedCredentialIDs], ValueType.list([.string(credentialID)]))
    }

    func testAModeratorReachesNoOtherActionClass() async throws {
        let (stage, moderator, cell) = try await makeModeratedStage()
        let awaited5 = await admitToMembership(moderator, to: cell)
        XCTAssertEqual(awaited5, .signed)
        let awaited6 = await admit(stage.founder, to: stage.group)
        XCTAssertEqual(awaited6, .signed)
        let student = await identity("student:ada", displayName: "Ada Student")
        // An owner's role proposal is unknown to the membership cell.
        let ownerProposal = try await createProposal(
            try roleRequest(subject: student, role: TestRole.student), in: stage.group, as: stage.founder)
        let challenge = await membershipRefusal {
            try await cell.set(
                keypath: MembershipKeys.proposalChallenge,
                value: .object([Proposal.proposalID: .string(ownerProposal.proposalID), Proposal.decision: .string("approve")]),
                requester: moderator)
        }
        XCTAssertEqual(challenge, "proposal_unknown")
        // The moderator holds no role a rule for role.issue requires: the
        // vault would not count the approval, and the cell does not take it.
        let approval = try await approvalJSON(
            ownerProposal.proposal, by: moderator, evidence: nil, role: TestRole.moderator)
        let approve = await membershipRefusal {
            try await cell.set(
                keypath: MembershipKeys.proposalApprove,
                value: decidePayload(ownerProposal.proposalID, approval), requester: moderator)
        }
        XCTAssertEqual(approve, "proposal_unknown")
        // A role credential is not a membership credential: the vault
        // refuses to revoke it under membership.revoke.
        let roleID = try await issueRoleThroughTheGroup(stage, to: await identity("researcher:grace", displayName: "Grace"))
        let revoke = await membershipRefusal {
            try await cell.set(
                keypath: MembershipKeys.revokePropose,
                value: .object([Proposal.credentialIDs: .list([.string(roleID)])]), requester: moderator)
        }
        XCTAssertEqual(revoke, "vault_refused")
        // Unknown keys of the group cell are not keys of this cell.
        for key in [GroupEntityContract.proposalCreate, GroupEntityContract.ownerPropose, GroupEntityContract.roleRevoke] {
            let code = await membershipRefusal {
                try await cell.set(keypath: key, value: .object([:]), requester: moderator)
            }
            XCTAssertEqual(code, "agreement_or_proof_required", key)
        }
        let journal = try await vaultJournalCount(stage)
        XCTAssertEqual(journal, .integer(3), "genesis, the moderator amendment and the one role, nothing more")
    }

    func testAModeratorCanOnlyAdmitWithTheMemberRole() async throws {
        let (stage, moderator, cell) = try await makeModeratedStage()
        let awaited7 = await admitToMembership(moderator, to: cell)
        XCTAssertEqual(awaited7, .signed)
        let student = await identity("student:ada", displayName: "Ada Student")
        // A role in the payload is not read: the vault sets the member role.
        var payload = try admitPayload(student)
        payload[Proposal.role] = .string(TestRole.supervisor)
        let created = try created(
            from: try await cell.set(keypath: MembershipKeys.admitPropose, value: .object(payload), requester: moderator),
            "admit.propose")
        let decided = try await decideInMembership(created, in: cell, as: moderator)
        guard case .string(let id)? = decided[Proposal.resultRef] else { return XCTFail("not signed: \(decided)") }
        let signed = try await signedCredentials(stage)
        let credential = try XCTUnwrap(signed[id])
        XCTAssertEqual(credential.credentialSubject[OrganizationRoleCredential.Field.role], .string(TestRole.member.rawValue))
        // A moderator admits nobody to themselves.
        let selfAdmission = try await proposeAdmission(moderator, in: cell, as: moderator)
        let own = try await decideInMembership(selfAdmission, in: cell, as: moderator)
        XCTAssertEqual(own[Proposal.status], .string("failed"))
    }

    func testAModeratorRemovedByAnAmendmentIsRefusedAtTheNextCall() async throws {
        let (stage, moderator, cell) = try await makeModeratedStage()
        let awaited8 = await admitToMembership(moderator, to: cell)
        XCTAssertEqual(awaited8, .signed)
        let student = await identity("student:ada", displayName: "Ada Student")
        _ = try await proposeAdmission(student, in: cell, as: moderator)
        try await amendThroughTheVault(stage, to: try await moderatedPolicy(stage, moderators: []))
        let code = await membershipRefusal {
            try await cell.set(
                keypath: MembershipKeys.admitPropose, value: .object(try self.admitPayload(student)), requester: moderator)
        }
        // The Agreement's condition is asked again at the call: it no longer
        // holds, so the contract does not cover the call.
        XCTAssertEqual(code, "agreement_or_proof_required")
        let read = await membershipRefusal {
            try await cell.get(keypath: MembershipKeys.proposalsMine, requester: moderator)
        }
        XCTAssertEqual(read, "agreement_or_proof_required")
        let probe = try await cell.get(keypath: MembershipKeys.admission, requester: moderator)
        XCTAssertEqual(probe, .bool(false))
    }

    func testAStoppedGroupTakesNoMembershipProposal() async throws {
        let (stage, moderator, cell) = try await makeModeratedStage()
        let awaited9 = await admitToMembership(moderator, to: cell)
        XCTAssertEqual(awaited9, .signed)
        try await requestStop(on: stage.vault, as: stage.nodeOwner, reason: "Prøve: gruppa stoppes.")
        let student = await identity("student:ada", displayName: "Ada Student")
        let code = await membershipRefusal {
            try await cell.set(
                keypath: MembershipKeys.admitPropose, value: .object(try self.admitPayload(student)), requester: moderator)
        }
        XCTAssertEqual(code, "stopped")
    }

    // MARK: «Mine roller»: the holder's own roles (label myRole)

    /// A holder of a credential the group issued signs an Agreement with
    /// the membership cell and reads its own roles through `state`: the
    /// `state` of the group cell's `credentials.mine`, nothing more. It
    /// reaches no moderator key. A stranger gets no Agreement and nothing;
    /// without an Agreement, and on the cell owner's proof, `state` answers
    /// no one; a moderator without a credential reads no roles.
    func testAHolderReadsOnlyItsOwnRolesThroughTheMembershipCell() async throws {
        let (stage, moderator, cell) = try await makeModeratedStage()
        let student = await identity("student:ada", displayName: "Ada Student")
        let stranger = await identity("stranger", displayName: "En fremmed")
        let holderAwait1 = await admitToMembership(moderator, to: cell)
        XCTAssertEqual(holderAwait1, .signed)
        try await admitMemberThroughTheMembershipCell(student, in: cell, by: moderator)

        // Before an Agreement: the probe says yes, `state` says nothing.
        let holderProbe = try await cell.get(keypath: MembershipKeys.admissionAgreement, requester: student)
        XCTAssertEqual(holderProbe, .bool(true))
        let notModerator = try await cell.get(keypath: MembershipKeys.admission, requester: student)
        XCTAssertEqual(notModerator, .bool(false))
        await assertDenied("state without an Agreement") {
            try await cell.get(keypath: MembershipKeys.state, requester: student)
        }

        // With one: exactly what credentials.mine says in its state.
        let holderAwait2 = await admitToMembership(student, to: cell, grants: [(MembershipKeys.state, "r---")])
        XCTAssertEqual(holderAwait2, .signed)
        let state = try await cell.get(keypath: MembershipKeys.state, requester: student)
        let mine = try await stage.group.get(keypath: GroupEntityContract.credentialsMine, requester: student)
        guard case .object(let mineObject) = mine else { return XCTFail("credentials.mine: \(String(describing: mine))") }
        XCTAssertEqual(state, mineObject[GroupEntityCell.CredentialField.state])
        guard case .object(let stateObject) = state else { return XCTFail("state: \(String(describing: state))") }
        XCTAssertEqual(rows(stateObject["roles"]).count, 1)
        XCTAssertEqual(stateObject["hasRevoked"], .bool(false))
        // The credentials themselves stay in credentials.mine.
        XCTAssertNil(stateObject[GroupEntityCell.CredentialField.credentials])
        // No row says which cells use a role: no source knows it.
        XCTAssertNil(rows(stateObject["roles"]).first?["usedBy"])

        // The holder reaches no moderator key.
        let holderAwait3 = await admitToMembership(student, to: cell)
        XCTAssertEqual(holderAwait3, .signed)
        for key in GroupMembershipContract.writeKeys {
            let code = await membershipRefusal {
                try await cell.set(keypath: key, value: .object(try self.admitPayload(stranger)), requester: student)
            }
            XCTAssertNotNil(code, "the holder reached \(key)")
        }
        let proposals = await membershipRefusal {
            try await cell.get(keypath: MembershipKeys.proposalsMine, requester: student)
        }
        XCTAssertEqual(proposals, "denied")

        // A stranger: no Agreement, nothing.
        let strangerProbe = try await cell.get(keypath: MembershipKeys.admissionAgreement, requester: stranger)
        XCTAssertEqual(strangerProbe, .bool(false))
        let holderAwait4 = await admitToMembership(stranger, to: cell)
        XCTAssertNotEqual(holderAwait4, .signed)
        await assertDenied("state read by a stranger") {
            try await cell.get(keypath: MembershipKeys.state, requester: stranger)
        }
        // The cell owner's proof and the node owner open nothing.
        for (who, requester) in [("the cell owner", stage.cellOwner), ("the node owner", stage.nodeOwner)] {
            await assertDenied("state read by \(who)") {
                try await cell.get(keypath: MembershipKeys.state, requester: requester)
            }
        }
        // A moderator holds no credential of the group: no roles to read.
        await assertDenied("state read by a moderator without a credential") {
            try await cell.get(keypath: MembershipKeys.state, requester: moderator)
        }
    }

    /// «Mine roller» reads the membership cell by the label `myRole`, the
    /// configuration the group's definition builds for it carries that one
    /// reference, and the approved skeleton finds what it reads in what
    /// `state` answers.
    func testMineRollerReadsTheMembershipCellByTheLabelMyRole() async throws {
        let (stage, moderator, cell) = try await makeModeratedStage()
        let student = await identity("student:ada", displayName: "Ada Student")
        let holderAwait5 = await admitToMembership(moderator, to: cell)
        XCTAssertEqual(holderAwait5, .signed)
        try await admitMemberThroughTheMembershipCell(student, in: cell, by: moderator)
        let reference = GroupSurfaceConfiguration.myRoleReference(for: stage.definition)
        XCTAssertEqual(reference.label, "myRole")
        XCTAssertEqual(reference.endpoint, stage.definition.names.membershipEndpoint)
        let resolved = try await resolver.cellAtEndpoint(endpoint: reference.endpoint, requester: student)
        XCTAssertTrue(resolved === cell)
        let configuration = try GroupSurfaceConfiguration.make(.myRoles, for: stage.definition)
        XCTAssertEqual(configuration.cellReferences?.map(\.label), [reference.label])
        XCTAssertEqual(configuration.cellReferences?.map(\.endpoint), [reference.endpoint])
        XCTAssertEqual(configuration.cellReferences?.map(\.subscribeFeed), [false])

        let holderAwait6 = await admitToMembership(student, to: cell, grants: [(MembershipKeys.state, "r---")])
        XCTAssertEqual(holderAwait6, .signed)
        let state = try await cell.get(keypath: MembershipKeys.state, requester: student)
        let root: ValueType = .object([reference.label: .object([MembershipKeys.state: state])])
        // Every keypath the approved skeleton reads under myRole resolves.
        let skeleton = String(
            decoding: try GroupSurfaceConfiguration.skeletonData(.myRoles, for: stage.definition), as: UTF8.self)
        for path in ["myRole.state.roles", "myRole.state.revokedNotes"] {
            XCTAssertTrue(skeleton.contains("\"\(path)\""), path)
            let found = SkeletonCondition(scope: .root, keypath: path, exists: true).evaluate(root: root)
            XCTAssertTrue(found, path)
        }
    }

    // MARK: The condition

    /// The membership cell's moderator check (`admission.admitted`, which
    /// every moderator key asks at every call) reads the policy and nothing
    /// else: a member, matched on key, holding a role a rule naming
    /// membership.admit or membership.revoke requires, in a policy that
    /// names its member role. The group cell's lets in the owners only. The
    /// interop fixture `group.membership-contract` holds the same verdicts
    /// for Python and Go.
    func testTheConditionFollowsThePolicyOnly() throws {
        let inputs = try InteropFixturesV1Tests.membershipConditionInputs()
        XCTAssertFalse(inputs.rows.isEmpty)
        for row in inputs.rows {
            let policy = try XCTUnwrap(inputs.policies[row.policy])
            let presented = try XCTUnwrap(inputs.presented[row.presented])
            XCTAssertEqual(
                policy.membershipCellMember(presented) != nil, row.membership, "membership: \(row.policy) / \(row.presented)")
            XCTAssertEqual(
                policy.owners.contains { GroupKeyMaterial.same($0, presented) }, row.group,
                "group: \(row.policy) / \(row.presented)")
            let issued = inputs.issued.map(\.subject)
            XCTAssertEqual(
                GroupMembershipContract.isHolder(presented, issuedSubjectIDs: issued), row.holder,
                "holder: \(row.policy) / \(row.presented)")
            XCTAssertEqual(
                GroupMembershipContract.agreementAdmits(presented, policy: policy, issuedSubjectIDs: issued), row.agreement,
                "agreement: \(row.policy) / \(row.presented)")
        }
        // A holder is let in by the template's condition under every policy,
        // a revoked credential included, and reaches no moderator key; the
        // holder's uuid with another key holds nothing.
        XCTAssertTrue(inputs.rows.contains { $0.presented == "holder" && $0.policy == "wildcard" && $0.agreement && $0.membership == false })
        XCTAssertTrue(inputs.rows.contains { $0.presented == "moderator" && $0.policy == "owners-only" && $0.holder })
        XCTAssertTrue(inputs.rows.contains { $0.presented == "holder-other-key" && $0.agreement == false })
        XCTAssertFalse(GroupMembershipContract.isHolder(inputs.presented["holder"]!, issuedSubjectIDs: []))
        // A moderator is let into the membership cell and not into the
        // group cell; a stranger into neither.
        XCTAssertTrue(inputs.rows.contains { $0.presented == "moderator" && $0.membership && $0.group == false })
        XCTAssertTrue(inputs.rows.contains { $0.presented == "stranger" && $0.membership == false && $0.group == false })
    }
}
