// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
import CellBaseTestSupport
@_spi(Testing) @_spi(CellRuntimeRecovery) @testable import CellBase

// Decision 5 as shipped: an owner is matched on identity UUID, key,
// algorithm and curve, never on the display name. What the owner signs
// names them as the group holds them: the genesis seal as the definition
// names the founder, and a decision as the policy in force names the owner.
// A label that has changed since is told `owner_descriptor_label_differs`;
// the cell hands out the stored descriptor to decide under.
//   a founder who renamed                    testAFounderWhoRenamedIsAdmittedByKeyAndSignsTheSealOnlyUnderTheDefinitionsLabel
//   an owner who renamed                     testAnOwnerWhoRenamedProposesAndDecidesUnderTheStoredDescriptor
final class GroupOwnerRenameTests: GroupEntityCellTestCase {
    private typealias VaultField = OrganizationVaultCell.StateField

    private func rename(_ identity: Identity, to label: String) async {
        identity.displayName = label
        await vault.saveIdentity(identity)
    }

    func testAFounderWhoRenamedIsAdmittedByKeyAndSignsTheSealOnlyUnderTheDefinitionsLabel() async throws {
        let stage = try await makeGroupStage(create: false)
        let (group, founder) = (stage.group, stage.founder)
        let named = try XCTUnwrap(stage.definition.founders.first)
        XCTAssertEqual(named.displayName, "kjetil")
        await rename(founder, to: "Kjetil Renamed")
        let presented = try descriptor(founder)
        XCTAssertNotEqual(presented, named, "the descriptor kept its label")
        XCTAssertTrue(GroupKeyMaterial.same(presented, named))

        // Admitted by key, and served.
        let admitted = await admit(founder, to: group)
        XCTAssertEqual(admitted, .signed)
        let state = try await groupState(group, as: founder)
        XCTAssertEqual(state[GroupState.phase], .string("awaitingGenesis"))

        // The seal names the founder as the definition does; under another
        // label it is not signed, and nothing reaches the vault.
        let sealHash = try stage.definition.expectedSealHash().base64EncodedString()
        await assertGroupError(
            .refused(GroupEntityRefusal.ownerDescriptorLabelDiffers.rawValue), "a seal under a changed label"
        ) {
            try await group.set(
                keypath: GroupEntityContract.genesisCreate,
                value: .object([Genesis.sealHash: .string(sealHash)]),
                requester: founder)
        }
        await assertPhase(stage.vault, .awaitingGenesis)

        // Under the definition's label the same key signs it.
        await rename(founder, to: "kjetil")
        _ = try await group.set(
            keypath: GroupEntityContract.genesisCreate,
            value: .object([Genesis.sealHash: .string(sealHash)]),
            requester: founder)
        let created = try await groupState(group, as: founder)
        XCTAssertEqual(created[GroupState.phase], .string("ready"))
    }

    func testAnOwnerWhoRenamedProposesAndDecidesUnderTheStoredDescriptor() async throws {
        let stage = try await makeGroupStage()
        let (group, founder) = (stage.group, stage.founder)
        let ada = try await identity("student:ada")
        let stored = try XCTUnwrap(stage.definition.founders.first)
        await rename(founder, to: "Kjetil Renamed")
        let journal = try await vaultJournalCount(stage)

        // Admission matches the key, not the label.
        let admitted = await admit(founder, to: group)
        XCTAssertEqual(admitted, .signed)
        let probe = try await group.get(keypath: GroupEntityContract.admission, requester: founder)
        XCTAssertEqual(probe, .bool(true))

        // The proposal names the proposer as the group holds them.
        let created = try await createProposal(try roleRequest(subject: ada), in: group, as: founder)
        XCTAssertEqual(created.proposal.proposer, stored)
        XCTAssertNotEqual(created.proposal.proposer, try descriptor(founder))

        // The nonce comes with the descriptor to decide under: the stored one.
        let issued = try await challenge(created.proposalID, .approve, as: founder, in: group)
        XCTAssertEqual(issued.approver, stored)

        // A decision signed under the new label is refused before the nonce
        // is used, and nothing is signed.
        let relabelled = try await approvalJSON(
            created.proposal, by: founder, .approve,
            evidence: evidence(challenge: issued.challenge, approver: founder))
        await assertGroupError(
            .refused(GroupEntityRefusal.ownerDescriptorLabelDiffers.rawValue), "a decision under a changed label"
        ) {
            try await group.set(
                keypath: GroupEntityContract.proposalApprove,
                value: self.decidePayload(created.proposalID, relabelled),
                requester: founder)
        }
        XCTAssertEqual(group.outstandingNonceCount, 1, "the refused decision used the nonce up")
        let journalAfterRefusal = try await vaultJournalCount(stage)
        XCTAssertEqual(journalAfterRefusal, journal)

        // The same key, signing under the stored descriptor the cell handed
        // out, decides, and the vault signs.
        var approval = OrganizationApproval(
            proposalHash: created.proposalHash,
            approver: issued.approver,
            role: TestRole.owner,
            decision: .approve,
            approvedAt: IdentityLinkProtocolService.iso8601(clock.now),
            freshAuthEvidence: evidence(challenge: issued.challenge, approver: founder))
        approval.signature = try await founder.sign(data: try approval.canonicalPayloadData())
        guard case .object(let decided)? = try await group.set(
            keypath: GroupEntityContract.proposalApprove,
            value: decidePayload(created.proposalID, try JSONEncoder().encode(approval)),
            requester: founder
        ) else {
            return XCTFail("the decision was not answered")
        }
        XCTAssertEqual(decided[Proposal.status], .string("signed"))
        let record = try XCTUnwrap(group.currentLog.records.first { $0.proposal.proposalID == created.proposalID })
        XCTAssertEqual(record.approvals.map(\.approver), [stored])
        let journalAfter = try await vaultJournalCount(stage)
        guard case .integer(let before)? = journal, case .integer(let after)? = journalAfter else {
            return XCTFail("the vault shows no journal count")
        }
        XCTAssertEqual(after, before + 1)
    }
}
