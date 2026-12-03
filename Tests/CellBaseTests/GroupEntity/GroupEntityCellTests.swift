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

// PDD informasjonssystemer-gruppeentitet, WP11, design §2, §3 and §6.
// test.ge.owns-cells: the group's two cells are owned by the group's own cell
// identity on a scaffold somebody else owns, the founders create the group
// through the group cell with their own keys, and what an owner reads there
// says in a fixed code why a group that cannot start is refused.

final class GroupEntityCellTests: GroupEntityCellTestCase {
    // MARK: Ownership

    func testBothCellsAreOwnedByTheGroupCellIdentityOnAScaffoldWithAnotherOwner() async throws {
        let stage = try await makeGroupStage()
        let stored = await vault.identity(for: FixtureGroup.identityContext, makeNewIfNotFound: false)
        let groupIdentity = try XCTUnwrap(stored)

        // Both cells have the identity the deployment file names as cell
        // owner, and it is the one stored for the group's identity context.
        for cell in [stage.vault as GeneralCell, stage.group as GeneralCell] {
            let owner = cell.storedOwnerIdentity
            XCTAssertEqual(owner.uuid, groupIdentity.uuid)
            XCTAssertEqual(try descriptor(owner), stage.definition.cellOwnerKey)
            XCTAssertNotEqual(owner.uuid, stage.nodeOwner.uuid, "the scaffold owner owns neither cell")
            XCTAssertNotEqual(owner.uuid, stage.founder.uuid, "a founder owns the group, not its cells")
            XCTAssertNotEqual(owner.uuid, stage.parties.custodian.uuid, "the group key is never a cell owner")
        }
        // Each answers at the name the group's definition gives it.
        let atGroupName = await resolver.liveNamedCell(named: FixtureGroup.cellName)
        let atVaultName = await resolver.liveNamedCell(named: FixtureGroup.vaultCellName)
        XCTAssertTrue(atGroupName === stage.group)
        XCTAssertTrue(atVaultName === stage.vault)

        // The group key signed the first status list and one journal entry,
        // and nothing for the cells: the admissions above were signed by the
        // cell owner.
        let journal = try await vaultState(stage.vault, as: stage.cellOwner)[OrganizationVaultCell.StateField.journalCount]
        XCTAssertEqual(journal, .integer(1))
    }

    func testScaffoldOwnerGetsNoAgreementOnTheGroupCellAndCannotProposeARole() async throws {
        let stage = try await makeGroupStage()
        let (group, scaffoldOwner) = (stage.group, stage.nodeOwner)
        let student = await identity("student:ada", displayName: "Ada")

        let probe = try await group.get(keypath: GroupEntityContract.admission, requester: scaffoldOwner)
        XCTAssertEqual(probe, .bool(false))
        let contract = await admit(scaffoldOwner, to: group)
        XCTAssertEqual(contract, .rejected)
        for grant in Self.ownerGrants {
            let alone = await group.addAgreement(ownerRequest(for: group, grants: [grant]), for: scaffoldOwner)
            XCTAssertEqual(alone, .rejected, "the scaffold owner was given \(grant.keypath)")
        }
        // The operator contract is the vault cell's. It opens nothing here.
        let operatorContract = await stage.vault.addAgreement(
            operatorRequest(for: stage.vault, grants: Self.operateGrants), for: scaffoldOwner
        )
        XCTAssertEqual(operatorContract, .signed)
        await assertDenied("state read by the scaffold owner") {
            try await group.get(keypath: GroupEntityContract.state, requester: scaffoldOwner)
        }
        await assertDenied("log read by the scaffold owner") {
            try await group.get(keypath: GroupEntityContract.log, requester: scaffoldOwner)
        }
        let roleValue = ValueType.object(try roleRequest(subject: student))
        await assertDenied("proposal.create by the scaffold owner") {
            try await group.set(keypath: GroupEntityContract.proposalCreate, value: roleValue, requester: scaffoldOwner)
        }
        // The keys the surfaces call are the same door: none opens.
        for key in [
            GroupEntityContract.newRoleSubmit, GroupEntityContract.newRoleRecipientSet, GroupEntityContract.roleNew,
            GroupEntityContract.ownerPropose, GroupEntityContract.agreementPropose, GroupEntityContract.roleRevoke,
        ] {
            await assertDenied("\(key) by the scaffold owner") {
                try await group.set(keypath: key, value: roleValue, requester: scaffoldOwner)
            }
        }
        XCTAssertEqual(group.draftCount, 0)
        // A proposal an owner made is not the scaffold owner's to decide.
        let created = try await createProposal(try roleRequest(subject: student), in: group, as: stage.founder)
        // Nor does the group give the scaffold owner a nonce to answer.
        await assertDenied("proposal.challenge by the scaffold owner") {
            try await group.set(
                keypath: GroupEntityContract.proposalChallenge,
                value: .object([Proposal.proposalID: .string(created.proposalID), Proposal.decision: .string("approve")]),
                requester: scaffoldOwner
            )
        }
        let approval = try await approvalJSON(
            created.proposal, by: scaffoldOwner,
            evidence: evidence(challenge: Data(repeating: 7, count: 32), approver: scaffoldOwner)
        )
        for key in [GroupEntityContract.proposalApprove, GroupEntityContract.proposalReject] {
            await assertDenied("\(key) by the scaffold owner") {
                try await group.set(keypath: key, value: self.decidePayload(created.proposalID, approval), requester: scaffoldOwner)
            }
        }
        let sealHash = try stage.definition.expectedSealHash().base64EncodedString()
        await assertDenied("genesis.create by the scaffold owner") {
            try await group.set(
                keypath: GroupEntityContract.genesisCreate,
                value: .object([Genesis.sealHash: .string(sealHash)]),
                requester: scaffoldOwner
            )
        }
        // Nothing was signed, and the owner's proposal still waits untouched.
        let journal = try await vaultJournalCount(stage)
        XCTAssertEqual(journal, .integer(1))
        XCTAssertEqual(stage.group.currentLog.records.map(\.status), [.pending])
        XCTAssertEqual(stage.group.currentLog.records.first?.approvals, [])
    }

    // MARK: Genesis

    func testFounderReadsTheSealSignsItAndTheGroupExists() async throws {
        // One founder.
        let stage = try await makeGroupStage(create: false)
        let (group, founder) = (stage.group, stage.founder)
        let events = GroupTestFlowCollector()

        // Before the contract the founder reads the probe and nothing else,
        // and hears nothing.
        let probe = try await group.get(keypath: GroupEntityContract.admission, requester: founder)
        XCTAssertEqual(probe, .bool(true))
        await assertDenied("genesis.seal before the contract") {
            try await group.get(keypath: GroupEntityContract.genesisSeal, requester: founder)
        }
        do {
            _ = try await group.flow(requester: founder)
            XCTFail("the flow was opened before the contract")
        } catch {
            XCTAssertEqual(error as? StreamState, .denied)
        }
        let admitted = await admit(founder, to: group)
        let feed = try await group.flow(requester: founder)
        events.cancellable = feed.sink(receiveCompletion: { _ in }, receiveValue: { events.append($0) })
        XCTAssertEqual(admitted, .signed)

        // What the founder is shown is the seal the deployment file derives.
        guard case .object(let seal) = try await group.get(keypath: GroupEntityContract.genesisSeal, requester: founder) else {
            return XCTFail("genesis.seal is not an object")
        }
        let expectedHash = try stage.definition.expectedSealHash()
        XCTAssertEqual(seal[Genesis.sealHash], .string(expectedHash.base64EncodedString()))
        XCTAssertEqual(seal[Genesis.signedBy], .list([]))
        XCTAssertEqual(seal[Genesis.genesisOpenUntil], .string(FixtureGroup.genesisOpenUntil))
        XCTAssertEqual(rows(seal[Genesis.founders]).map { $0["uuid"] }, [.string(founder.uuid)])
        guard case .data(let sealJSON)? = seal[Genesis.sealJSON] else {
            return XCTFail("genesis.seal carries no seal bytes")
        }
        let shown = try JSONDecoder().decode(OrganizationGenesisSeal.self, from: sealJSON)
        XCTAssertEqual(try shown.sealHash(), expectedHash)
        XCTAssertEqual(shown.custodianKey, stage.definition.custodianKey)

        // Before genesis the state says so, and carries the same seal.
        let before = try await groupState(group, as: founder)
        XCTAssertEqual(before[GroupState.phase], .string("awaitingGenesis"))
        XCTAssertEqual(before[GroupState.genesis], .object(seal))
        XCTAssertEqual(before[GroupState.owners], .list([]))
        XCTAssertEqual(before[GroupState.proposals], .list([]))
        XCTAssertEqual(before[GroupState.roles], .list([]))
        XCTAssertEqual(before[GroupState.journal], .list([]))
        XCTAssertEqual(before[GroupState.stopped], .bool(false))

        // Another seal than the one shown is not signed.
        await assertGroupError(.invalidPayload("seal_not_expected"), "another seal hash") {
            try await group.set(
                keypath: GroupEntityContract.genesisCreate,
                value: .object([Genesis.sealHash: .string(Data(repeating: 7, count: 32).base64EncodedString())]),
                requester: founder
            )
        }
        await assertGroupError(.invalidPayload("sealHash_missing"), "no seal hash") {
            try await group.set(keypath: GroupEntityContract.genesisCreate, value: .object([:]), requester: founder)
        }
        await assertGroupError(.invalidPayload("payload_not_an_object"), "a payload that is not an object") {
            try await group.set(keypath: GroupEntityContract.genesisCreate, value: .string("ja"), requester: founder)
        }
        let untouched = try await vaultState(stage.vault, as: stage.cellOwner)
        XCTAssertEqual(untouched[OrganizationVaultCell.StateField.phase], .string("awaitingGenesis"))

        // The founder signs with their own key, and the group exists.
        let created = try await group.set(
            keypath: GroupEntityContract.genesisCreate,
            value: seal[Genesis.sealHash].map { .object([Genesis.sealHash: $0]) } ?? .null,
            requester: founder
        )
        XCTAssertEqual(created, .object([Genesis.created: .bool(true), Genesis.signedBy: .list([.string(founder.uuid)])]))

        let vaultState = try await vaultState(stage.vault, as: stage.cellOwner)
        XCTAssertEqual(vaultState[OrganizationVaultCell.StateField.phase], .string("ready"))
        XCTAssertEqual(vaultState[OrganizationVaultCell.StateField.sealHash], .string(expectedHash.base64EncodedString()))
        // The seal the vault holds carries the founder's own signature.
        let stored = try await storedSnapshot(of: stage.vault)
        XCTAssertEqual(stored.seal.signatures.map(\.founder), [try descriptor(founder)])
        XCTAssertNoThrow(try stored.seal.verify(initialPolicy: try stage.definition.initialPolicy()))

        let after = try await groupState(group, as: founder)
        XCTAssertEqual(after[GroupState.phase], .string("ready"))
        XCTAssertEqual(after[GroupState.sealHash], .string(expectedHash.base64EncodedString()))
        XCTAssertEqual(rows(after[GroupState.owners]).map { $0["id"] }, [.string(founder.uuid)])
        XCTAssertEqual(rows(after[GroupState.owners]).map { $0["name"] }, [.string("kjetil")])
        XCTAssertEqual(after[GroupState.policyLabel], .string("Policy v1 · siden 01.12.2026"))
        XCTAssertEqual(after[GroupState.selectedTemplate], .string(OwnershipAgreement.rolesOneGovernanceAll.templateID))
        XCTAssertEqual(rows(after[GroupState.agreement]).map { $0["requires"] }, [
            .string("én eier"), .string("alle eiere"), .string("alle eiere"),
        ])
        XCTAssertEqual(rows(after[GroupState.agreementTemplates]).count, OwnershipAgreement.templates.count)
        XCTAssertEqual(after[GroupState.rolesCount], .string("0 aktive"))
        XCTAssertEqual(after[GroupState.hasProposals], .bool(false))
        XCTAssertEqual(rows(after[GroupState.journal]).count, 1, "the vault's genesis entry")
        XCTAssertNil(after[GroupState.genesis])

        // The log notes the creation, storage holds it, and the feed carries
        // an event with the seal hash and nothing else.
        let log = try await storedLog(of: group)
        XCTAssertEqual(log.events.map(\.kind), [GroupProposalEventKind.genesis])
        XCTAssertEqual(log.events.first?.actorUUID, founder.uuid)
        XCTAssertTrue(log.isIntact())
        let event = try await awaitEvent(GroupEntityCell.genesisCreatedTopic, in: events)
        XCTAssertEqual(event.origin, group.uuid)
        guard case .object(let content) = event.content else {
            return XCTFail("the event carries no object")
        }
        XCTAssertEqual(content, [Genesis.sealHash: .string(expectedHash.base64EncodedString())])

        // A group that exists is not created again.
        await assertGroupError(.notReady(nil), "genesis.create on a group that exists") {
            try await group.set(
                keypath: GroupEntityContract.genesisCreate,
                value: .object([Genesis.sealHash: .string(expectedHash.base64EncodedString())]),
                requester: founder
            )
        }
        await assertGroupError(.notReady(nil), "genesis.seal on a group that exists") {
            try await group.get(keypath: GroupEntityContract.genesisSeal, requester: founder)
        }
    }

    func testTwoFoundersBothSignBeforeTheGroupExists() async throws {
        let stage = try await makeGroupStage(founderNames: ["kjetil", "petter"], create: false)
        let group = stage.group
        let (kjetil, petter) = (stage.founders[0], stage.founders[1])
        let sealHash = try stage.definition.expectedSealHash().base64EncodedString()
        let payload = ValueType.object([Genesis.sealHash: .string(sealHash)])
        for founder in stage.founders {
            let admitted = await admit(founder, to: group)
            XCTAssertEqual(admitted, .signed)
        }

        let first = try await group.set(keypath: GroupEntityContract.genesisCreate, value: payload, requester: kjetil)
        XCTAssertEqual(first, .object([Genesis.created: .bool(false), Genesis.signedBy: .list([.string(kjetil.uuid)])]))
        let waiting = try await vaultState(stage.vault, as: stage.cellOwner)
        XCTAssertEqual(waiting[OrganizationVaultCell.StateField.phase], .string("awaitingGenesis"), "one signature of two creates nothing")

        // Signing again adds nothing: one signature per founder.
        let again = try await group.set(keypath: GroupEntityContract.genesisCreate, value: payload, requester: kjetil)
        XCTAssertEqual(again, first)

        // The other founder sees who has signed.
        guard case .object(let seal) = try await group.get(keypath: GroupEntityContract.genesisSeal, requester: petter) else {
            return XCTFail("genesis.seal is not an object")
        }
        XCTAssertEqual(seal[Genesis.signedBy], .list([.string(kjetil.uuid)]))

        let second = try await group.set(keypath: GroupEntityContract.genesisCreate, value: payload, requester: petter)
        XCTAssertEqual(second, .object([
            Genesis.created: .bool(true),
            Genesis.signedBy: .list([.string(kjetil.uuid), .string(petter.uuid)]),
        ]))
        let state = try await groupState(group, as: petter)
        XCTAssertEqual(state[GroupState.phase], .string("ready"))
        XCTAssertEqual(rows(state[GroupState.owners]).map { $0["name"] }, [.string("kjetil"), .string("petter")])
        let stored = try await storedSnapshot(of: stage.vault)
        XCTAssertEqual(Set(stored.seal.signatures.map(\.founder.uuid)), [kjetil.uuid, petter.uuid])
    }

    // MARK: State

    func testStateCarriesTestKeyNoteWhileKeyIsExportable() async throws {
        let stage = try await makeGroupStage(create: false)
        let (group, founder) = (stage.group, stage.founder)
        let admitted = await admit(founder, to: group)
        XCTAssertEqual(admitted, .signed)

        // The note is derived from what the vault says about its key, in
        // every phase, and is exactly the approved text.
        let approved = "Testnøkkel på staging: gruppenøkkelen ligger i programvare i hvelvet til KMS finnes."
        let before = try await groupState(group, as: founder)
        XCTAssertEqual(before[GroupState.keyNote], .string(approved))

        try await createGroupThroughTheGroupCell(stage)
        let ready = try await groupState(group, as: founder)
        XCTAssertEqual(ready[GroupState.keyNote], .string(approved))
        XCTAssertEqual(ready[GroupState.keyIsExportable], .bool(true))
        XCTAssertEqual(ready[GroupState.keyKind], .string("software-test"))
        let vault = try await vaultState(stage.vault, as: stage.cellOwner)
        XCTAssertEqual(vault[OrganizationVaultCell.StateField.keyIsExportable], .bool(true))
    }

    func testRefusedGroupShowsAFounderThreeFieldsAndNothingElse() async throws {
        // The window closes with nothing created: empty storage is refused.
        let stage = try await makeGroupStage(create: false)
        let (group, founder) = (stage.group, stage.founder)
        let admitted = await admit(founder, to: group)
        XCTAssertEqual(admitted, .signed)
        clock.now = FixtureGroup.afterGenesis

        let state = try await groupState(group, as: founder)
        XCTAssertEqual(Set(state.keys), Self.groupRefusedFields)
        XCTAssertEqual(state[GroupState.phase], .string("refused"))
        XCTAssertEqual(state[GroupState.refusal], .string(GroupEntityRefusal.snapshotMissing.rawValue))
        XCTAssertEqual(state[GroupState.keyNote], .string(FixtureGroup.messages.sentence(.keyNoteSoftware)))

        // Nothing is created and nothing is shown of the seal.
        let sealHash = try stage.definition.expectedSealHash().base64EncodedString()
        await assertGroupError(.notReady(.snapshotMissing), "genesis.create after the window") {
            try await group.set(
                keypath: GroupEntityContract.genesisCreate,
                value: .object([Genesis.sealHash: .string(sealHash)]),
                requester: founder
            )
        }
        await assertGroupError(.notReady(.snapshotMissing), "genesis.seal after the window") {
            try await group.get(keypath: GroupEntityContract.genesisSeal, requester: founder)
        }

        // On a node whose host holds no group for the cell, nobody is a
        // founder, so nobody reads.
        let unregistered = try await restoreUnregisteredGroupCell(uuid: group.uuid, owner: stage.cellOwner)
        let probe = try await unregistered.get(keypath: GroupEntityContract.admission, requester: founder)
        XCTAssertEqual(probe, .bool(false))
        let contract = await admit(founder, to: unregistered)
        XCTAssertEqual(contract, .rejected)
        await assertDenied("state without a registered group") {
            try await unregistered.get(keypath: GroupEntityContract.state, requester: founder)
        }
    }

    func testStoppedVaultRefusesGenesisThroughTheGroupCell() async throws {
        let stage = try await makeGroupStage(create: false)
        let (group, founder) = (stage.group, stage.founder)
        let admitted = await admit(founder, to: group)
        XCTAssertEqual(admitted, .signed)
        try await requestStop(on: stage.vault, as: stage.nodeOwner, reason: "Stoppet av drift før opprettelse.")

        let sealHash = try stage.definition.expectedSealHash().base64EncodedString()
        await assertGroupError(.stopped, "genesis.create on a stopped vault") {
            try await group.set(
                keypath: GroupEntityContract.genesisCreate,
                value: .object([Genesis.sealHash: .string(sealHash)]),
                requester: founder
            )
        }
        // Reads still work, and say that the group is stopped.
        let state = try await groupState(group, as: founder)
        XCTAssertEqual(state[GroupState.stopped], .bool(true))
        XCTAssertEqual(state[GroupState.phase], .string("awaitingGenesis"))
    }

    // MARK: The log in storage

    func testLogBytesThatAreNotALogRefuseTheGroupAndAreLeftAsTheyWere() async throws {
        let stage = try await makeGroupStage()
        let damaged = Data("ikke en logg".utf8)
        try await rewriteStoredLog(of: stage.group, to: damaged)

        let restarted = try await restartGroup(stage)
        let (group, founder) = (restarted.group, restarted.founder)
        XCTAssertFalse(group === stage.group)
        XCTAssertEqual(group.uuid, stage.group.uuid)

        // The vault is ready; the group is refused by its own log. A founder
        // named by the deployment file is still let in to read why.
        let vault = try await vaultState(restarted.vault, as: restarted.cellOwner)
        XCTAssertEqual(vault[OrganizationVaultCell.StateField.phase], .string("ready"))
        let admitted = await admit(founder, to: group)
        XCTAssertEqual(admitted, .signed)
        let state = try await groupState(group, as: founder)
        XCTAssertEqual(Set(state.keys), Self.groupRefusedFields)
        XCTAssertEqual(state[GroupState.refusal], .string(GroupEntityRefusal.logUndecodable.rawValue))
        let storedLogData = try await storedGroupCell(uuid: group.uuid).persistedLogData
        XCTAssertEqual(storedLogData, damaged)

        // A log whose chain does not verify is refused the same way.
        var broken = stage.group.currentLog
        XCTAssertEqual(broken.events.count, 1)
        broken.events[0].sequence = 4
        try await rewriteStoredLog(of: stage.group, to: try JSONEncoder().encode(broken))
        let again = try await restartGroup(stage)
        let admittedAgain = await admit(founder, to: again.group)
        XCTAssertEqual(admittedAgain, .signed)
        let brokenState = try await groupState(again.group, as: founder)
        XCTAssertEqual(brokenState[GroupState.refusal], .string(GroupEntityRefusal.logUndecodable.rawValue))
    }

    func testLogThatSaysTheGroupExistsRefusesAVaultThatSaysItNeverDid() async throws {
        let stage = try await makeGroupStage()
        let storedKinds = try await storedLog(of: stage.group).events.map(\.kind)
        XCTAssertEqual(storedKinds, [GroupProposalEventKind.genesis])
        // Someone with the disk removes the vault's snapshot and leaves the
        // group's log. The genesis window is still open.
        // The node's record of genesis goes with it, or the vault would
        // itself refuse a lost snapshot.
        try await rewriteStoredSnapshot(of: stage.vault) { _ in nil }
        genesisRecorded = false

        let restarted = try await restartGroup(stage)
        let (group, founder) = (restarted.group, restarted.founder)
        let vault = try await vaultState(restarted.vault, as: restarted.cellOwner)
        XCTAssertEqual(vault[OrganizationVaultCell.StateField.phase], .string("awaitingGenesis"))

        let admitted = await admit(founder, to: group)
        XCTAssertEqual(admitted, .signed)
        let state = try await groupState(group, as: founder)
        XCTAssertEqual(Set(state.keys), Self.groupRefusedFields)
        XCTAssertEqual(state[GroupState.refusal], .string(GroupEntityRefusal.vaultBehindGroupLog.rawValue))

        // The founder cannot create the group a second time through here.
        let sealHash = try stage.definition.expectedSealHash().base64EncodedString()
        await assertGroupError(.notReady(.vaultBehindGroupLog), "a second genesis") {
            try await group.set(
                keypath: GroupEntityContract.genesisCreate,
                value: .object([Genesis.sealHash: .string(sealHash)]),
                requester: founder
            )
        }
        let after = try await vaultState(restarted.vault, as: restarted.cellOwner)
        XCTAssertEqual(after[OrganizationVaultCell.StateField.phase], .string("awaitingGenesis"))
    }
}
