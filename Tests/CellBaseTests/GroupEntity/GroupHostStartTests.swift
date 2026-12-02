// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
import CellBaseTestSupport
@_spi(Testing) @_spi(CellRuntimeRecovery) @testable import CellBase

// GroupEntityHost.start (design §3.3, §4, §5, §6, G10, G19). Carries over the
// scaffold's deployment-registration suite: what was `register` and `boot`
// on process statics is now one start of one host on one resolver.
//   start never creates an identity          testAMissingIdentityFailsStartAndNothingIsRegisteredOrMade
//   start runs on every boot                 testAStartTwiceInOneProcessChangesNothing
//   a configured stop                        testAConfiguredStopIsInPlaceBeforeAnyCellServesAndNoKeyLiftsIt
//   a stop that would fail open (G19)        testAStopTheCellWouldNotTakeOrForAnAnchorNobodyRunsFailsStart
//   an installed value cannot be swapped     testAnotherDefinitionForARunningGroupFailsStartAndTheFirstStays
//   a name taken by something else           testANameTheResolverHoldsForSomethingElseFailsStart
//   optional groups                          testAnOptionalGroupWithAFaultIsRefusedAndTheOthersStart
//   test host (G6)                           testTheTestHostMarksEveryStateAndRefusesNonExportableCustody
//   the accepting verifier                   testTheAcceptingVerifierTakesOnlyTheChallengeTheCellIssued
final class GroupHostStartTests: GroupHostStartTestCase {

    func testAMissingIdentityFailsStartAndNothingIsRegisteredOrMade() async throws {
        let founder = try await identity("founder:kjetil")
        // The definition names two keys the node holds under other contexts
        // than the ones a host looks them up by.
        let elsewhereOwner = try await identity("elsewhere:owner")
        let elsewhereCustodian = try await identity("elsewhere:custodian")
        var parties = Parties(founders: [founder], custodian: elsewhereCustodian, cellOwner: elsewhereOwner)
        var definition = try groupDefinition(parties)
        let names = [definition.names.group, definition.names.vault]

        var error = try await startNodeFailing([definition])
        XCTAssertEqual(error, .group(definition.anchor, .cellOwnerUnavailable))
        var resolved = await resolvedNames(names)
        XCTAssertEqual(resolved, [], "a resolve was added before the identities were checked")
        XCTAssertNil(host.entry(for: definition.anchor), "nothing is registered")
        let madeOwner = await vault.identity(for: FixtureGroup.identityContext, makeNewIfNotFound: false)
        XCTAssertNil(madeOwner, "start made the cell owner identity")

        // With the cell owner there, the custodian is the one missing.
        parties.cellOwner = try await identity(FixtureGroup.identityContext)
        definition = try groupDefinition(parties)
        error = try await startNodeFailing([definition])
        XCTAssertEqual(error, .group(definition.anchor, .custodianUnavailable))
        resolved = await resolvedNames(names)
        XCTAssertEqual(resolved, [])
        let madeCustodian = await vault.identity(for: FixtureGroup.custodianContext, makeNewIfNotFound: false)
        XCTAssertNil(madeCustodian, "start made the custodian identity")

        // With both there, the group starts and waits for its founders.
        parties.custodian = try await identity(FixtureGroup.custodianContext)
        definition = try groupDefinition(parties)
        let report = try await startNode([definition])
        XCTAssertEqual(report.status(of: definition.anchor), .awaitingGenesis)
        XCTAssertNil(report.ledgerRefusal)
        resolved = await resolvedNames(names)
        XCTAssertEqual(Set(resolved), Set(names))
        let line = try XCTUnwrap(report.group(definition.anchor))
        XCTAssertEqual(line.trustTier, .pinned)
        XCTAssertNotNil(line.groupCellUUID)
        XCTAssertNotNil(line.vaultCellUUID)
    }

    func testAStartTwiceInOneProcessChangesNothing() async throws {
        let stage = try await startStage()
        let snapshot = try XCTUnwrap(stage.vault.persistedSnapshotData)
        let ledger = try currentLedger()

        // The host's owner starts again in the same process, as a boot does.
        let again = try await host.start(declared: [stage.definition, stage.definition])
        XCTAssertEqual(again.groups.count, 1, "an equal definition twice is one group")
        XCTAssertEqual(again.status(of: stage.definition.anchor), .ready)
        let vaultAgain = await liveVault(stage.definition)
        let groupAgain = await liveGroup(stage.definition)
        XCTAssertTrue(vaultAgain === stage.vault)
        XCTAssertTrue(groupAgain === stage.group)
        XCTAssertEqual(stage.vault.persistedSnapshotData, snapshot)
        XCTAssertEqual(try currentLedger(), ledger, "a second start writes nothing to the ledger")
        let state = try await vaultState(stage.vault, as: stage.cellOwner)
        XCTAssertEqual(state[Field.phase], .string("ready"))
        XCTAssertEqual(state[Field.stopped], .bool(false))
        // Founding the group appended its active record after the cells.
        let view = try ledgerView()
        XCTAssertEqual(view.records.map(\.kind), [.cells, .active])
        XCTAssertEqual(view.group(stage.definition.anchor)?.cells?.vaultCellUUID, stage.vault.uuid)
        XCTAssertEqual(view.group(stage.definition.anchor)?.cells?.groupCellUUID, stage.group.uuid)
    }

    func testAConfiguredStopIsInPlaceBeforeAnyCellServesAndNoKeyLiftsIt() async throws {
        let stage = try await startStage()
        let reason = "Stopped by the operator for an audit."
        let (restarted, report) = try await restartStage(
            stage, options: GroupStartOptions(configStops: [stage.definition.anchor: reason]))
        XCTAssertEqual(report.status(of: stage.definition.anchor), .stopped)
        XCTAssertEqual(report.group(stage.definition.anchor)?.configuredStop, true)
        let state = try await vaultState(restarted.vault, as: stage.cellOwner)
        XCTAssertEqual(state[Field.stopped], .bool(true))

        // Nothing is proposed while stopped.
        let ada = try await identity("student:ada")
        await assertGroupError(.stopped, "a proposal on a group the configuration stops") {
            try await self.createProposal(try self.roleRequest(subject: ada), in: restarted.group, as: stage.founder)
        }
        // The operator's resume lifts a ledger stop; this one is not the
        // ledger's, and stays.
        let control = GroupOperatorControl(host: host)
        do {
            _ = try await control.resume(stage.definition.anchor, as: nodeOwner)
            XCTFail("a resume lifted a configured stop")
        } catch let error as GroupOperatorControlError {
            XCTAssertEqual(error, .refused(OrganizationVaultCellError.stopNotRecorded.reasonCode))
        }
        let status = await host.status(of: stage.definition.anchor)
        XCTAssertEqual(status, .stopped)
        XCTAssertNil(try ledgerView().group(stage.definition.anchor)?.stop, "a configured stop is not a ledger record")

        // The next start without it serves again.
        let free = try await restartStage(stage)
        XCTAssertEqual(free.report.status(of: stage.definition.anchor), .ready)
    }

    func testAStopTheCellWouldNotTakeOrForAnAnchorNobodyRunsFailsStart() async throws {
        let parties = try await makeParties()
        let definition = try groupDefinition(parties)
        let names = [definition.names.group, definition.names.vault]
        let tooLong = String(repeating: "a", count: GroupLedgerRecord.reasonLengths.upperBound + 1)
        for reason in ["short", "   short      ", tooLong] {
            let error = try await startNodeFailing(
                [definition], options: GroupStartOptions(configStops: [definition.anchor: reason]))
            XCTAssertEqual(error, .stopReasonInvalid(definition.anchor), "\(reason.count) characters")
            XCTAssertNil(host.entry(for: definition.anchor))
            let resolved = await resolvedNames(names)
            XCTAssertEqual(resolved, [])
        }
        // A typo in the stop's anchor stops the start: a stop that cannot
        // fail open must not be dropped silently.
        let typo = try GroupAnchor(validating: "entity:ifi-informasjonssytemer")
        let error = try await startNodeFailing(
            [definition], options: GroupStartOptions(configStops: [typo: "Stopped by the operator."]))
        XCTAssertEqual(error, .unknownStopAnchor(typo.id))
        let resolved = await resolvedNames(names)
        XCTAssertEqual(resolved, [], "the start failed before a cell was made")

        // The shortest and the longest reason a stop record takes are taken.
        for length in [GroupLedgerRecord.reasonLengths.lowerBound, GroupLedgerRecord.reasonLengths.upperBound] {
            let report = try await startNode(
                [definition], options: GroupStartOptions(configStops: [definition.anchor: String(repeating: "a", count: length)]))
            XCTAssertEqual(report.status(of: definition.anchor), .stopped)
        }
    }

    func testAnotherDefinitionForARunningGroupFailsStartAndTheFirstStays() async throws {
        let stage = try await startStage()
        var draft = try makeDraft(stage.parties)
        draft.messages = FixtureGroup.messages
        draft.displayName = "Another display name"
        let other = try GroupDefinition(validating: draft)
        do {
            _ = try await host.start(declared: [other])
            XCTFail("another definition was started over the first")
        } catch let error as GroupStartError {
            XCTAssertEqual(error, .group(other.anchor, .definitionConflict))
        }
        // Two definitions under one anchor in one start.
        do {
            _ = try await host.start(declared: [stage.definition, other])
            XCTFail("one anchor with two definitions was started")
        } catch let error as GroupStartError {
            XCTAssertEqual(error, .definitionsConflict(stage.definition.anchor, other.anchor))
        }
        let status = await host.status(of: stage.definition.anchor)
        XCTAssertEqual(status, .ready)
        XCTAssertEqual(host.entry(for: stage.definition.anchor)?.definition, stage.definition)

        // Another operator is another host, and a resolver takes one.
        let intruder = try await identity("intruder")
        do {
            _ = try await GroupEntityHost(
                testing: resolver, identityVault: vault, nodeOwner: intruder,
                adapters: makeAdapters(custody: GroupTestCustody(vault: vault)), clock: clock)
            XCTFail("a second host was attached to the resolver")
        } catch let refused as GroupEntityRefused {
            XCTAssertEqual(refused.code, .hostAlreadyAttached)
        }
        XCTAssertEqual(resolver.groupTable.hostContext?.nodeOwnerKey, try descriptor(nodeOwner))
    }

    func testANameTheResolverHoldsForSomethingElseFailsStart() async throws {
        let parties = try await makeParties()
        let definition = try groupDefinition(parties)
        // Something else has the vault's name, under another owner.
        try await boot(withLedger: false)
        let squatter = try await identity("squatter")
        try await resolver.addCellResolve(
            name: definition.names.vault,
            cellScope: .scaffoldUnique,
            persistency: .persistant,
            identityDomain: "test:squatter",
            owner: squatter,
            ownerPolicy: .strict,
            type: OrganizationVaultCell.self)
        do {
            _ = try await host.start(declared: [definition])
            XCTFail("the group was started beside a vault that is not its own")
        } catch let error as GroupStartError {
            XCTAssertEqual(error, .group(definition.anchor, .definitionConflict))
        }
        let groupName = await resolver.resolveOwnerPolicy(named: definition.names.group)
        XCTAssertNil(groupName, "the group cell was registered beside a vault that is not the group's")
        XCTAssertNil(host.entry(for: definition.anchor))

        // A group may not take the directory cell's name either.
        XCTAssertThrowsError(try GroupNames(validatingGroup: GroupDirectoryCell.cellName, vault: "SomeVault"))
    }

    func testAnOptionalGroupWithAFaultIsRefusedAndTheOthersStart() async throws {
        let parties = try await makeParties()
        let fixture = try groupDefinition(parties)
        // The second group's file names a cell owner key the node's
        // identity vault does not hold under the group's owner context.
        let second = try await secondGroup(slug: "unprovisioned", displayName: "Unprovisioned group")
        let anchor = second.definition.anchor
        let outside = EphemeralIdentityVault()
        let madeStranger = await outside.identity(for: "elsewhere", makeNewIfNotFound: true)
        let strangerOwner = try XCTUnwrap(madeStranger)
        var draft = second.definition.draft
        draft.cellOwnerKey = try descriptor(strangerOwner)
        let unprovisioned = try GroupDefinition(validating: draft)

        let error = try await startNodeFailing([fixture, unprovisioned])
        XCTAssertEqual(error, .group(anchor, .cellOwnerNotExpected))

        let report = try await startNode(
            [fixture, unprovisioned], options: GroupStartOptions(optional: [anchor]))
        XCTAssertEqual(report.status(of: fixture.anchor), .awaitingGenesis)
        XCTAssertEqual(report.status(of: anchor), .refused(.cellOwnerNotExpected))
        XCTAssertNil(report.group(anchor)?.vaultCellUUID)
        let resolved = await resolvedNames([unprovisioned.names.group, unprovisioned.names.vault])
        XCTAssertEqual(resolved, [])
    }

    func testTheTestHostMarksEveryStateAndRefusesNonExportableCustody() async throws {
        let stage = try await startStage()
        let groupShown = try await groupState(stage.group, as: stage.founder)
        XCTAssertEqual(groupShown[GroupState.testHost], .bool(true))
        let vaultShown = try await vaultState(stage.vault, as: stage.cellOwner)
        XCTAssertEqual(vaultShown[Field.testHost], .bool(true))
        let operated = try await GroupOperatorControl(host: host).state(of: stage.definition.anchor, as: nodeOwner)
        XCTAssertFalse(operated.stopped)

        // A group that requires a key nobody can export does not run on a
        // test host: a software key would stand in for it unseen.
        let second = try await secondGroup()
        var draft = second.definition.draft
        draft.keyCustody = .nonExportableRequired
        let sealed = try GroupDefinition(validating: draft)
        let error = try await startNodeFailing([stage.definition, sealed])
        XCTAssertEqual(error, .group(sealed.anchor, .softwareKeyNotAllowed))
    }

    func testTheAcceptingVerifierTakesOnlyTheChallengeTheCellIssued() async throws {
        freshAuthVerifier = AcceptingFreshAuthVerifier()
        let parties = try await makeParties()
        let definition = try groupDefinition(parties)
        try await startNode([definition])
        let stage = try await stageOnCurrentNode(parties: parties, definition: definition, verifier: nil)
        try await createGroupThroughTheGroupCell(stage)
        let ada = try await identity("student:ada")
        let created = try await createProposal(try roleRequest(subject: ada), in: stage.group, as: stage.founder)

        // Evidence for a challenge the cell did not issue is refused.
        let made = AcceptingFreshAuthVerifier.evidence(for: Data(repeating: 7, count: 32), at: clock.now)
        let forged = try await approvalJSON(created.proposal, by: stage.founder, evidence: made)
        do {
            _ = try await stage.group.set(
                keypath: GroupEntityContract.proposalApprove,
                value: decidePayload(created.proposalID, forged), requester: stage.founder)
            XCTFail("an approval over a challenge the cell never issued was taken")
        } catch is GroupEntityCellError {
        }

        // Evidence for the issued challenge is taken once.
        let issued = try await challenge(created.proposalID, .approve, as: stage.founder, in: stage.group)
        let evidence = AcceptingFreshAuthVerifier.evidence(for: issued.challenge, at: clock.now)
        let approval = try await approvalJSON(created.proposal, by: stage.founder, evidence: evidence)
        let answer = try await stage.group.set(
            keypath: GroupEntityContract.proposalApprove,
            value: decidePayload(created.proposalID, approval), requester: stage.founder)
        guard case .object(let decided)? = answer else { return XCTFail("no answer") }
        XCTAssertEqual(decided[Proposal.status], .string("signed"))
        XCTAssertEqual(AcceptingFreshAuthVerifier.method, "test")
        XCTAssertEqual(evidence.method, "test", "the evidence says it is a test's")
    }
}
