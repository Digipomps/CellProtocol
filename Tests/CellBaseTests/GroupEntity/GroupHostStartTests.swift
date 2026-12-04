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
//   a fault after the configuration passed   testAFaultAfterTheConfigurationPassedIsReportedNotThrown
//   a stop when the ledger cannot be read    testAStopForAnAnchorTheUnreadableLedgerMayHoldIsReported
//   a configured stop that did not take      testAConfiguredStopThatDidNotTakeFailsStartAndTheGroupNeverServes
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

    /// purpose://candidate.informasjonssystemer-gruppeentitet.access-in-agreement
    /// The host registers a membership cell beside each group cell it
    /// starts, with the same owner identity, and no other cell for it.
    func testTheHostStartsAMembershipCellBesideTheGroupCell() async throws {
        let stage = try await startStage(create: false)
        let entry = try XCTUnwrap(resolver.groupTable.entry(for: stage.definition.anchor))
        let cell = try await membershipCell(stage)
        XCTAssertEqual(entry.state.membershipCellUUID, cell.uuid)
        XCTAssertEqual(cell.storedOwnerIdentity.uuid, stage.cellOwner.uuid)
        XCTAssertEqual(
            Set([entry.state.groupCellUUID, entry.state.vaultCellUUID, entry.state.membershipCellUUID].compactMap { $0 }).count, 3)
        // Before genesis nobody gets in: the condition reads the policy in
        // force, and there is none.
        let probe = try await cell.get(keypath: GroupMembershipContract.admission, requester: stage.founder)
        XCTAssertEqual(probe, .bool(false))
        // The ledger records the group's two cells, as before.
        let cells = try XCTUnwrap(try ledgerView().group(stage.definition.anchor)?.cells)
        XCTAssertEqual(cells.groupCellUUID, stage.group.uuid)
        XCTAssertEqual(cells.vaultCellUUID, stage.vault.uuid)
    }

    /// A name another cell holds leaves the group without a membership
    /// cell; the group itself starts and serves its owners as before.
    func testAMembershipCellNameHeldByAnotherCellLeavesTheGroupWithoutOne() async throws {
        let parties = try await makeParties()
        let definition = try groupDefinition(parties)
        await CredentialStatusRegistry.shared.clear()
        try await boot(withLedger: false)
        try await resolver.addCellResolve(
            name: definition.names.membership, cellScope: .scaffoldUnique, persistency: .ephemeral,
            identityDomain: "test:squatter", owner: try await identity("squatter"), ownerPolicy: .strict,
            type: GeneralCell.self)
        let report = try await host.start(declared: [definition], options: GroupStartOptions())
        XCTAssertEqual(report.status(of: definition.anchor), .awaitingGenesis)
        let entry = try XCTUnwrap(resolver.groupTable.entry(for: definition.anchor))
        XCTAssertNil(entry.state.membershipCellUUID)
        XCTAssertNotNil(entry.state.groupCellUUID)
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
        let control = GroupOperatorControl(host: host)
        let operated = try await control.state(of: stage.definition.anchor, as: nodeOwner)
        XCTAssertFalse(operated.stopped)
        XCTAssertTrue(operated.testHost, "the operator's answer is marked too")
        let stopped = try await control.stop(stage.definition.anchor, reason: "test host mark", as: nodeOwner)
        XCTAssertTrue(stopped.testHost)
        let resumed = try await control.resume(stage.definition.anchor, as: nodeOwner)
        XCTAssertTrue(resumed.testHost)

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

        func approve(_ evidence: IdentityLinkFreshAuthEvidence) async throws -> ValueType? {
            let approval = try await approvalJSON(created.proposal, by: stage.founder, evidence: evidence)
            return try await stage.group.set(
                keypath: GroupEntityContract.proposalApprove,
                value: decidePayload(created.proposalID, approval), requester: stage.founder)
        }

        // Evidence for a challenge the cell did not issue is refused, while
        // a nonce for this very answer is outstanding.
        let first = try await challenge(created.proposalID, .approve, as: stage.founder, in: stage.group)
        let forged = Data(repeating: 7, count: 32)
        XCTAssertNotEqual(forged, first.challenge)
        await assertGroupError(
            .refused(GroupApprovalNonceRefusal.challengeMismatch.rawValue), "evidence for a challenge never issued") {
            try await approve(AcceptingFreshAuthVerifier.evidence(for: forged, at: clock.now))
        }

        // The verifier takes its own method only: evidence of another method
        // over the issued challenge is refused by the verifier, and the
        // nonce it was made for is spent.
        let passkey = IdentityLinkFreshAuthEvidence(
            method: "passkey", challenge: first.challenge,
            performedAt: ISO8601DateFormatter().string(from: clock.now))
        await assertGroupError(.refused("fresh_auth_invalid"), "evidence of another method") {
            try await approve(passkey)
        }

        // Taken once: the same challenge again finds no outstanding nonce.
        await assertGroupError(
            .refused(GroupApprovalNonceRefusal.missing.rawValue), "evidence for a nonce already spent") {
            try await approve(AcceptingFreshAuthVerifier.evidence(for: first.challenge, at: clock.now))
        }

        // Evidence for a newly issued challenge is taken, once.
        let issued = try await challenge(created.proposalID, .approve, as: stage.founder, in: stage.group)
        let evidence = AcceptingFreshAuthVerifier.evidence(for: issued.challenge, at: clock.now)
        let answer = try await approve(evidence)
        guard case .object(let decided)? = answer else { return XCTFail("no answer") }
        XCTAssertEqual(decided[Proposal.status], .string("signed"))
        do {
            _ = try await approve(evidence)
            XCTFail("the same evidence was taken twice")
        } catch is GroupEntityCellError {
        }

        // On its own, the verifier compares method and challenge.
        let verifier = AcceptingFreshAuthVerifier()
        let approver = try descriptor(stage.founder)
        let own = await verifier.verify(
            evidence: evidence, expectedChallenge: issued.challenge, approver: approver, now: clock.now)
        XCTAssertTrue(own)
        let other = await verifier.verify(
            evidence: evidence, expectedChallenge: first.challenge, approver: approver, now: clock.now)
        XCTAssertFalse(other, "evidence for one challenge is not evidence for another")
        let otherMethod = await verifier.verify(
            evidence: passkey, expectedChallenge: first.challenge, approver: approver, now: clock.now)
        XCTAssertFalse(otherMethod)
        XCTAssertEqual(AcceptingFreshAuthVerifier.method, "test")
        XCTAssertEqual(evidence.method, "test", "the evidence says it is a test's")
    }

    func testAFaultAfterTheConfigurationPassedIsReportedNotThrown() async throws {
        let parties = try await makeParties()
        let fixture = try groupDefinition(parties)
        let second = try await secondGroup()
        // Custody answers for the configuration check of each group, and
        // then stops answering: the fault comes after the start has passed
        // its configuration, while groups are being registered.
        custodyFailure = (.unavailable, 2)
        let report = try await startNode([fixture, second.definition])
        for definition in [fixture, second.definition] {
            XCTAssertEqual(report.status(of: definition.anchor), .refused(.custodianUnavailable), definition.anchor.id)
            XCTAssertNil(report.group(definition.anchor)?.vaultCellUUID)
            let resolved = await resolvedNames([definition.names.group, definition.names.vault])
            XCTAssertEqual(resolved, [], definition.anchor.id)
        }
        XCTAssertNil(report.ledgerRefusal)

        // Custody back: the next start runs both.
        custodyFailure = nil
        let next = try await startNode([fixture, second.definition])
        XCTAssertEqual(next.status(of: fixture.anchor), .awaitingGenesis)
        XCTAssertEqual(next.status(of: second.definition.anchor), .awaitingGenesis)
    }

    func testAStopForAnAnchorTheUnreadableLedgerMayHoldIsReported() async throws {
        let parties = try await makeParties()
        let definition = try groupDefinition(parties)
        // The node anchor cannot be read: the node ledger, and which groups
        // it declares, are not known.
        let anchorFile = anchorDirectory.appendingPathComponent(FileGroupNodeAnchorStore.fileName)
        try Data("not json".utf8).write(to: anchorFile)
        let unknown = try GroupAnchor(slug: "declared-in-the-ledger")
        let report = try await startNode(
            [definition], options: GroupStartOptions(configStops: [unknown: "Stopped by the operator."]))
        XCTAssertEqual(report.ledgerRefusal, .ledgerUnavailable)
        XCTAssertEqual(report.status(of: definition.anchor), .refused(.ledgerUnavailable))
        let line = try XCTUnwrap(report.group(unknown), "the stop is not reported")
        XCTAssertEqual(line.status, .refused(.ledgerUnavailable))
        XCTAssertTrue(line.configuredStop)
        XCTAssertNil(line.vaultCellUUID)
        XCTAssertEqual(try Data(contentsOf: anchorFile), Data("not json".utf8))
        XCTAssertEqual(storage.storedUUIDs, [], "something was stored")
    }

    /// A new process whose table drops every configured stop it is given,
    /// as a fault in it would, and `start` on it.
    private func startDroppingConfiguredStops(
        _ definitions: [GroupDefinition], options: GroupStartOptions
    ) async throws -> GroupRegistrationReport {
        await CredentialStatusRegistry.shared.clear()
        try await boot(withLedger: false)
        resolver.groupTable.dropsNewConfiguredStopsForTesting = true
        return try await host.start(declared: definitions, options: options)
    }

    func testAConfiguredStopThatDidNotTakeFailsStartAndTheGroupNeverServes() async throws {
        let stage = try await startStage()
        let anchor = stage.definition.anchor
        let stops = [anchor: "Stopped by the operator for an audit."]
        let ada = try await identity("student:ada")

        // The group is not otherwise refused and not optional: the start
        // throws, and the group is held refused before it does. A group
        // after it in the same start is started all the same.
        let second = try await secondGroup()
        do {
            _ = try await startDroppingConfiguredStops(
                [stage.definition, second.definition], options: GroupStartOptions(configStops: stops))
            XCTFail("the start went through with a configured stop that did not take")
        } catch let error as GroupStartError {
            XCTAssertEqual(error, .stopNotTaken(anchor))
        }
        let secondStatus = await host.status(of: second.definition.anchor)
        XCTAssertEqual(secondStatus, .awaitingGenesis, "the group after the one whose stop did not take was not started")
        XCTAssertNil(host.entry(for: anchor)?.state.configuredStop, "the table took the stop after all")
        try await assertGroupRefusedEverywhere(
            stage.definition, .restoreFailed, founder: stage.founder, cellOwner: stage.cellOwner)
        let restarted = try await stageOnCurrentNode(
            parties: stage.parties, definition: stage.definition, verifier: stage.verifier)
        do {
            _ = try await issueRoleThroughTheGroup(restarted, to: ada)
            XCTFail("a group whose configured stop did not take issued a role")
        } catch {}

        // The same start again in the process, as a boot that starts twice
        // does: it throws again, and the group stays refused.
        do {
            _ = try await host.start(
                declared: [stage.definition, second.definition], options: GroupStartOptions(configStops: stops))
            XCTFail("a second start went through with a configured stop that did not take")
        } catch let error as GroupStartError {
            XCTAssertEqual(error, .stopNotTaken(anchor))
        }
        let again = await host.status(of: anchor)
        XCTAssertEqual(again, .refused(.restoreFailed))

        // Listed as optional, the group is refused in the report instead.
        let optional = try await startDroppingConfiguredStops(
            [stage.definition], options: GroupStartOptions(optional: [anchor], configStops: stops))
        XCTAssertEqual(optional.status(of: anchor), .refused(.restoreFailed))
        XCTAssertFalse(optional.group(anchor)?.configuredStop ?? true)

        // The control: a table that takes the stop stops the group, and the
        // start goes through.
        let control = try await startNode([stage.definition], options: GroupStartOptions(configStops: stops))
        XCTAssertEqual(control.status(of: anchor), .stopped)
        XCTAssertEqual(control.group(anchor)?.configuredStop, true)
    }
}
