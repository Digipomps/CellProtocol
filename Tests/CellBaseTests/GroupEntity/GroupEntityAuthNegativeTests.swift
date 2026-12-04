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

// PDD informasjonssystemer-gruppeentitet, WP11, design §2.
// test.cell.auth-negative: nobody reaches either group cell except through
// the Agreement that cell signs for them. A stranger, a descriptor without
// its key, the scaffold owner, a role holder and the cells' own owner
// identity are each refused where they have no business, on every key.

final class GroupEntityAuthNegativeTests: GroupEntityCellTestCase {
    private func sealPayload(_ stage: GroupStage) throws -> ValueType {
        .object([Genesis.sealHash: .string(try stage.definition.expectedSealHash().base64EncodedString())])
    }

    /// Every key of both cells, tried as `requester`. None is answered.
    private func assertEveryKeyDenied(
        _ who: String,
        _ requester: Identity,
        _ stage: GroupStage,
        line: UInt = #line
    ) async throws {
        let (group, vault) = (stage.group, stage.vault)
        let payload = try sealPayload(stage)
        for key in GroupEntityContract.readKeys {
            await assertDenied("group \(key) read by \(who)", line: line) {
                try await group.get(keypath: key, requester: requester)
            }
            await assertDenied("group \(key).owners read by \(who)", line: line) {
                try await group.get(keypath: key + ".owners", requester: requester)
            }
        }
        for key in GroupEntityContract.writeKeys {
            await assertDenied("group \(key) set by \(who)", line: line) {
                try await group.set(keypath: key, value: payload, requester: requester)
            }
        }
        for key in OrganizationVaultCellContract.ownerOnlyReads.sorted() + [OrganizationVaultCellContract.operateState] {
            await assertDenied("vault \(key) read by \(who)", line: line) {
                try await vault.get(keypath: key, requester: requester)
            }
        }
        for key in OrganizationVaultCellContract.ownerOnlyMutations.sorted() + [OrganizationVaultCellContract.operateStop] {
            await assertDenied("vault \(key) set by \(who)", line: line) {
                try await vault.set(keypath: key, value: payload, requester: requester)
            }
        }
    }

    private func journalCount(_ stage: GroupStage) async throws -> ValueType? {
        try await vaultState(stage.vault, as: stage.cellOwner)[OrganizationVaultCell.StateField.journalCount]
    }

    // MARK: Wrong requester

    func testStrangerIsNotAdmittedAndEveryKeyIsDenied() async throws {
        let stage = try await makeGroupStage()
        let stranger = try await identity("stranger")

        let groupProbe = try await stage.group.get(keypath: GroupEntityContract.admission, requester: stranger)
        XCTAssertEqual(groupProbe, .bool(false))
        let vaultProbe = try await stage.vault.get(keypath: OrganizationVaultCellContract.operatorAdmission, requester: stranger)
        XCTAssertEqual(vaultProbe, .bool(false))

        // No contract on either cell, whatever is asked for.
        let whole = await admit(stranger, to: stage.group)
        XCTAssertEqual(whole, .rejected)
        for grant in Self.ownerGrants {
            let alone = await stage.group.addAgreement(ownerRequest(for: stage.group, grants: [grant]), for: stranger)
            XCTAssertEqual(alone, .rejected, "a stranger was given \(grant.keypath)")
        }
        let unconditional = ownerRequest(for: stage.group)
        unconditional.conditions = []
        let withoutCondition = await stage.group.addAgreement(unconditional, for: stranger)
        XCTAssertEqual(withoutCondition, .rejected)
        let operatorContract = await stage.vault.addAgreement(
            operatorRequest(for: stage.vault, grants: Self.operateGrants), for: stranger
        )
        XCTAssertEqual(operatorContract, .rejected)

        try await assertEveryKeyDenied("a stranger", stranger, stage)

        // The stranger's own descriptor is all identity.describe gives.
        guard case .object(let own) = try await stage.group.get(
            keypath: GroupEntityContract.describeIdentity, requester: stranger
        ) else {
            return XCTFail("identity.describe did not answer a requester who proves the key")
        }
        XCTAssertEqual(Set(own.keys), ["uuid", "displayName", "publicKey", "algorithm", "curveType"])
        XCTAssertEqual(own["uuid"], .string(stranger.uuid))
        XCTAssertEqual(own["publicKey"], .string(try descriptor(stranger).publicKey.base64EncodedString()))
        // It is the form the deployment file takes.
        let asFile = try JSONDecoder().decode(
            IdentityPublicKeyDescriptor.self,
            from: try JSONEncoder().encode(ValueType.object(own))
        )
        XCTAssertEqual(asFile, try descriptor(stranger))

        let journal = try await journalCount(stage)
        XCTAssertEqual(journal, .integer(1))
    }

    func testProbeAnswersFalseForADescriptorWithoutKeyProof() async throws {
        let stage = try await makeGroupStage()
        // A member's public descriptor, presented without the key behind it.
        let impostor = IdentityLinkProtocolService.identity(from: try descriptor(stage.founder))
        let operatorImpostor = IdentityLinkProtocolService.identity(from: try descriptor(stage.nodeOwner))

        let memberProbe = try await stage.group.get(keypath: GroupEntityContract.admission, requester: stage.founder)
        XCTAssertEqual(memberProbe, .bool(true))
        let groupProbe = try? await stage.group.get(keypath: GroupEntityContract.admission, requester: impostor)
        XCTAssertNotEqual(groupProbe, .bool(true))
        let vaultProbe = try? await stage.vault.get(
            keypath: OrganizationVaultCellContract.operatorAdmission, requester: operatorImpostor
        )
        XCTAssertNotEqual(vaultProbe, .bool(true))

        // identity.describe answers only a requester who proves the key.
        let described = try? await stage.group.get(keypath: GroupEntityContract.describeIdentity, requester: impostor)
        if case .object? = described {
            XCTFail("identity.describe answered a descriptor without its key")
        }

        let contract = await admit(impostor, to: stage.group)
        XCTAssertEqual(contract, .rejected)
        // The member's own contract does not carry over to the impostor.
        try await assertEveryKeyDenied("a descriptor without its key", impostor, stage)
    }

    func testCellOwnerIdentityIsNotAnOwnerOfTheGroup() async throws {
        let stage = try await makeGroupStage(create: false)
        let (group, cellOwner) = (stage.group, stage.cellOwner)

        // The identity that owns both cells is not a founder and not a
        // member. Its proof of ownership opens the vault cell's keys and
        // none of the group cell's.
        let probe = try await group.get(keypath: GroupEntityContract.admission, requester: cellOwner)
        XCTAssertEqual(probe, .bool(false))
        await assertDenied("state read by the cell owner") {
            try await group.get(keypath: GroupEntityContract.state, requester: cellOwner)
        }
        await assertDenied("genesis.seal read by the cell owner") {
            try await group.get(keypath: GroupEntityContract.genesisSeal, requester: cellOwner)
        }
        let payload = try sealPayload(stage)
        await assertDenied("genesis.create by the cell owner") {
            try await group.set(keypath: GroupEntityContract.genesisCreate, value: payload, requester: cellOwner)
        }
        let vault = try await vaultState(stage.vault, as: cellOwner)
        XCTAssertEqual(vault[OrganizationVaultCell.StateField.phase], .string("awaitingGenesis"))
    }

    func testRoleHolderIsNotAdmittedToTheGroupCell() async throws {
        let stage = try await makeGroupStage()
        let student = await identity("student:ada", displayName: "Ada")
        let credential = try await issueRole(to: student, approvedBy: [stage.founder], in: stage.vault, as: stage.cellOwner)
        XCTAssertFalse(credential.id.isEmpty)

        let probe = try await stage.group.get(keypath: GroupEntityContract.admission, requester: student)
        XCTAssertEqual(probe, .bool(false))
        let contract = await admit(student, to: stage.group)
        XCTAssertEqual(contract, .rejected)
        try await assertEveryKeyDenied("a role holder", student, stage)
    }

    func testSubmittingAnotherMembersApprovalIsRefused() async throws {
        let stage = try await makeGroupStage(founderNames: ["kjetil", "petter"])
        let group = stage.group
        let (kjetil, petter) = (stage.founders[0], stage.founders[1])
        let sara = await identity("founder:sara", displayName: "sara")
        let created = try await createProposal(amendRequest(addOwner: try descriptor(sara)), in: group, as: kjetil)
        let other = try await createProposal(amendRequest(templateID: OwnershipAgreement.allTwo.templateID), in: group, as: kjetil)

        func refused(_ code: String, _ what: String, _ approval: Data, as requester: Identity, line: UInt = #line) async {
            await assertGroupError(.refused(code), what, line: line) {
                try await group.set(
                    keypath: GroupEntityContract.proposalApprove,
                    value: self.decidePayload(created.proposalID, approval),
                    requester: requester
                )
            }
        }

        // Petter's approval is real: his key, his passkey assertion. Kjetil
        // cannot hand it in for him.
        let pettersOwn = try await approvalJSON(
            created.proposal, by: petter,
            evidence: try await freshAuth(created.proposal, .approve, approver: petter)
        )
        await refused("approver_not_requester", "another owner's approval", pettersOwn, as: kjetil)

        // Kjetil signs an approval that names Petter as the approver, and
        // Petter's session is made to hand it in.
        var forged = try JSONDecoder().decode(OrganizationApproval.self, from: pettersOwn)
        forged.approvedAt = "2026-12-02T12:00:01Z"
        forged.signature = try await kjetil.sign(data: try forged.canonicalPayloadData())
        await refused(
            "approval_signature_invalid", "an approval in Petter's name signed with Kjetil's key",
            try JSONEncoder().encode(forged), as: petter
        )

        // An approval of another proposal, and an approval sent to the key
        // that rejects.
        let forOther = try await approvalJSON(
            other.proposal, by: petter,
            evidence: try await freshAuth(other.proposal, .approve, approver: petter)
        )
        await refused("approval_for_other_proposal", "an approval of another proposal", forOther, as: petter)
        await assertGroupError(.refused("decision_mismatch"), "an approval sent to proposal.reject") {
            try await group.set(
                keypath: GroupEntityContract.proposalReject,
                value: self.decidePayload(created.proposalID, pettersOwn),
                requester: petter
            )
        }
        await assertGroupError(.refused("proposal_unknown"), "a decision on a proposal that does not exist") {
            try await group.set(
                keypath: GroupEntityContract.proposalApprove,
                value: self.decidePayload(UUID().uuidString, pettersOwn),
                requester: petter
            )
        }
        await assertGroupError(.invalidPayload("approvalJSON_undecodable"), "bytes that are not an approval") {
            try await group.set(
                keypath: GroupEntityContract.proposalApprove,
                value: self.decidePayload(created.proposalID, Data("{}".utf8)),
                requester: petter
            )
        }

        // Nothing was recorded for either proposal, and nothing was signed.
        XCTAssertEqual(group.currentLog.records.map(\.approvals.count), [0, 0])
        XCTAssertEqual(group.currentLog.events.map(\.kind), ["genesis", "created", "created"])
        XCTAssertEqual(stage.verifier?.calls.count, 0)
        let journal = try await journalCount(stage)
        XCTAssertEqual(journal, .integer(1))

        // Handed in by Petter himself, the same approval counts.
        guard case .object(let answer)? = try await group.set(
            keypath: GroupEntityContract.proposalApprove,
            value: decidePayload(created.proposalID, pettersOwn),
            requester: petter
        ) else {
            return XCTFail("the approval was not answered")
        }
        XCTAssertEqual(answer[Proposal.status], .string("pending"))
        XCTAssertEqual(group.currentLog.records.first?.approvals.map(\.approver.uuid), [petter.uuid])
    }

    func testRemovedOwnerLosesAccessWithTheContractStillInHand() async throws {
        let stage = try await makeGroupStage(founderNames: ["kjetil", "petter"])
        let group = stage.group
        let (kjetil, petter) = (stage.founders[0], stage.founders[1])
        let before = try await groupState(group, as: petter)
        XCTAssertEqual(before[GroupState.phase], .string("ready"))

        // Both owners approve a policy without Petter. Nobody touches his
        // contract or the cell's member list.
        let removal = try await createProposal(amendRequest(removeOwnerUUID: petter.uuid), in: group, as: kjetil)
        try await decide(removal, in: group, as: petter)
        let adopted = try await decide(removal, in: group, as: kjetil)
        XCTAssertEqual(adopted[Proposal.status], .string("signed"))

        // The contract's condition is asked again at every access, and the
        // policy in force no longer names him.
        let probe = try await group.get(keypath: GroupEntityContract.admission, requester: petter)
        XCTAssertEqual(probe, .bool(false))
        try await assertEveryKeyDenied("an owner the policy no longer names", petter, stage)
        let again = await admit(petter, to: group)
        XCTAssertEqual(again, .rejected)
        // He is still a founder in the deployment file. That counts only
        // while there is no policy in force to ask.
        XCTAssertTrue(stage.definition.founders.contains(try descriptor(petter)))
        let state = try await groupState(group, as: kjetil)
        XCTAssertEqual(rows(state[GroupState.owners]).map { $0["name"] }, [.string("kjetil")])
    }

    // MARK: Wrong keypath

    func testUnknownKeypathAndUngrantedKeypathAreDenied() async throws {
        let stage = try await makeGroupStage(founderNames: ["kjetil", "petter"], create: false)
        let (group, vault) = (stage.group, stage.vault)
        let (kjetil, petter) = (stage.founders[0], stage.founders[1])
        let payload = try sealPayload(stage)

        // A grant outside the template is refused, alone or with the rest.
        let outside: [(keypath: String, permission: String)] = [
            ("feed", "rw--"),
            ("feed", "-w--"),
            ("secrets", "r---"),
            (GroupEntityContract.state, "rw--"),
            (GroupEntityContract.genesisCreate, "-w-s"),
            (OrganizationVaultCellContract.operateStop, "-w--"),
            (OrganizationVaultCellContract.sign, "-w--"),
        ]
        for extra in outside {
            let alone = await group.addAgreement(ownerRequest(for: group, grants: [extra]), for: kjetil)
            XCTAssertEqual(alone, .rejected, "a contract with \(extra.permission) on \(extra.keypath) was signed")
            let together = await group.addAgreement(
                ownerRequest(for: group, grants: Self.ownerGrants + [extra]), for: kjetil
            )
            XCTAssertEqual(together, .rejected, "a contract with the owners' grants and \(extra.keypath) was signed")
        }

        // A founder with the whole contract: keys that do not exist are not
        // answered, on either cell.
        let whole = await admit(kjetil, to: group)
        XCTAssertEqual(whole, .signed)
        // The contract grants the flow. It is no key: a get finds nothing
        // there, and a set is denied.
        do {
            let value = try await group.get(keypath: GroupEntityCell.feedKey, requester: kjetil)
            XCTFail("a get of the flow was answered: \(value)")
        } catch {}
        await assertDenied("group feed set by a founder") {
            try await group.set(keypath: GroupEntityCell.feedKey, value: payload, requester: kjetil)
        }
        for key in ["secrets", "logData", "state2", OrganizationVaultCellContract.ledger] {
            await assertDenied("group \(key) read by a founder") {
                try await group.get(keypath: key, requester: kjetil)
            }
            await assertDenied("group \(key) set by a founder") {
                try await group.set(keypath: key, value: payload, requester: kjetil)
            }
        }
        for key in ["secrets", "feed", "snapshotData", GroupEntityContract.state + "2"] {
            await assertDenied("vault \(key) read by a founder") {
                try await vault.get(keypath: key, requester: kjetil)
            }
            await assertDenied("vault \(key) set by a founder") {
                try await vault.set(keypath: key, value: payload, requester: kjetil)
            }
        }

        // A founder whose contract carries one grant has that one and no
        // other.
        let narrow = await group.addAgreement(
            ownerRequest(for: group, grants: [(GroupEntityContract.state, "r---")]), for: petter
        )
        XCTAssertEqual(narrow, .signed)
        let state = try await groupState(group, as: petter)
        XCTAssertEqual(state[GroupState.phase], .string("awaitingGenesis"))
        await assertDenied("genesis.seal without the grant") {
            try await group.get(keypath: GroupEntityContract.genesisSeal, requester: petter)
        }
        await assertDenied("genesis.create without the grant") {
            try await group.set(keypath: GroupEntityContract.genesisCreate, value: payload, requester: petter)
        }
        await assertDenied("a set on a read grant") {
            try await group.set(keypath: GroupEntityContract.state, value: payload, requester: petter)
        }
        // Nobody signed the seal on the way.
        guard case .object(let seal) = try await group.get(keypath: GroupEntityContract.genesisSeal, requester: kjetil) else {
            return XCTFail("genesis.seal is not an object")
        }
        XCTAssertEqual(seal[Genesis.signedBy], .list([]))
    }

    // MARK: Wrong purpose

    func testUnknownPurposeIsRefusedAndWP12PurposesAreAccepted() async throws {
        let stage = try await makeGroupStage(founderNames: ["kjetil", "petter"], create: false)
        let group = stage.group
        let (kjetil, petter) = (stage.founders[0], stage.founders[1])
        for founder in stage.founders {
            let admitted = await admit(founder, to: group)
            XCTAssertEqual(admitted, .signed)
        }
        let sealHash = ValueType.string(try stage.definition.expectedSealHash().base64EncodedString())
        let field = GroupEntityCell.purposeField

        for purpose: ValueType in [
            .string(GroupEntityContract.unknownPurpose),
            .string("purpose://candidate.informasjonssystemer-gruppeentitet.payments"),
            .string(""),
            .integer(1),
        ] {
            await assertGroupError(.refused("purpose_unknown"), "purpose \(purpose)") {
                try await group.set(
                    keypath: GroupEntityContract.genesisCreate,
                    value: .object([Genesis.sealHash: sealHash, field: purpose]),
                    requester: kjetil
                )
            }
        }
        guard case .object(let seal) = try await group.get(keypath: GroupEntityContract.genesisSeal, requester: kjetil) else {
            return XCTFail("genesis.seal is not an object")
        }
        XCTAssertEqual(seal[Genesis.signedBy], .list([]), "a refused purpose signed nothing")

        // The purposes WP12's surfaces state are accepted, and so is none.
        let prefix = FixtureGroup.purposePrefix
        let first = try await group.set(
            keypath: GroupEntityContract.genesisCreate,
            value: .object([Genesis.sealHash: sealHash, field: .string(prefix + "owner-surface")]),
            requester: kjetil
        )
        XCTAssertEqual(first, .object([Genesis.created: .bool(false), Genesis.signedBy: .list([.string(kjetil.uuid)])]))
        let second = try await group.set(
            keypath: GroupEntityContract.genesisCreate,
            value: .object([Genesis.sealHash: sealHash, field: .string(prefix + "approve")]),
            requester: petter
        )
        guard case .object(let created)? = second else {
            return XCTFail("genesis.create did not answer")
        }
        XCTAssertEqual(created[Genesis.created], .bool(true))
        for purpose in GroupEntityContract.acceptedPurposes(prefix: FixtureGroup.purposePrefix) {
            XCTAssertTrue(purpose.hasPrefix(prefix))
        }
    }

    // MARK: No side door to the vault

    func testVaultCellOwnerKeysRefuseEveryoneButTheGroupCellIdentity() async throws {
        let stage = try await makeGroupStage()
        let (vault, founder, scaffoldOwner) = (stage.vault, stage.founder, stage.nodeOwner)
        let stranger = try await identity("stranger")
        let student = await identity("student:ada", displayName: "Ada")

        // The founder holds the owners' contract on the group cell, and the
        // scaffold owner the operator contract on the vault cell.
        let operatorContract = await vault.addAgreement(
            operatorRequest(for: vault, grants: Self.operateGrants), for: scaffoldOwner
        )
        XCTAssertEqual(operatorContract, .signed)
        let founderOnVault = await vault.addAgreement(
            operatorRequest(for: vault, grants: Self.operateGrants), for: founder
        )
        XCTAssertEqual(founderOnVault, .rejected)

        let roleValue = ValueType.object(try rolePayload(subject: student, proposer: founder))
        let seal = try await sealJSON(stage.definition, signedBy: stage.founders)
        for (who, requester) in [("founder", founder), ("scaffold owner", scaffoldOwner), ("stranger", stranger)] {
            for key in OrganizationVaultCellContract.ownerOnlyReads.sorted() {
                await assertDenied("vault \(key) read by the \(who)") {
                    try await vault.get(keypath: key, requester: requester)
                }
            }
            await assertDenied("vault propose by the \(who)") {
                try await vault.set(keypath: OrganizationVaultCellContract.propose, value: roleValue, requester: requester)
            }
            await assertDenied("vault sign by the \(who)") {
                try await vault.set(
                    keypath: OrganizationVaultCellContract.sign,
                    value: self.signPayload(bundleJSON: Data(), payloadJSON: Data()),
                    requester: requester
                )
            }
            await assertDenied("vault genesis by the \(who)") {
                try await vault.set(keypath: OrganizationVaultCellContract.genesis, value: self.genesisPayload(seal), requester: requester)
            }
        }
        let journal = try await journalCount(stage)
        XCTAssertEqual(journal, .integer(1))

        // The group cell identity is the one requester the keys answer.
        let ledger = try await vaultLedger(vault, as: stage.cellOwner)
        XCTAssertNotNil(ledger[OrganizationVaultCell.LedgerField.policyJSON])
    }

    /// purpose://candidate.informasjonssystemer-gruppeentitet.access-in-agreement
    /// A moderator holding a signed Agreement with the membership cell is
    /// let into that cell and into neither of the group's cells: every key
    /// of the group cell and the vault cell is refused, and nothing is
    /// signed.
    func testAModeratorWithAMembershipAgreementReachesNoKeyOfTheGroupCells() async throws {
        let (stage, moderator, cell) = try await makeModeratedStage()
        let signed = await admitToMembership(moderator, to: cell)
        XCTAssertEqual(signed, .signed)
        let groupProbe = try await stage.group.get(keypath: GroupEntityContract.admission, requester: moderator)
        XCTAssertEqual(groupProbe, .bool(false))
        let toGroup = await admit(moderator, to: stage.group)
        XCTAssertNotEqual(toGroup, .signed)
        let before = try await journalCount(stage)
        try await assertEveryKeyDenied("a moderator", moderator, stage)
        let after = try await journalCount(stage)
        XCTAssertEqual(after, before)
    }
}
