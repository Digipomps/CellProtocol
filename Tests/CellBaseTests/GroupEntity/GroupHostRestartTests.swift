// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
import CellBaseTestSupport
@_spi(Testing) @_spi(CellRuntimeRecovery) @testable import CellBase

// A restart (design §4 "Restore after restart", §6, G2, G3, G4, G10, G14).
// The logic half of the scaffold's restart suite: a new process is a new
// resolver and a new host on the same stored bytes and the same node anchor,
// and the groups come back from `start` alone. The file-level half (the
// scaffold's document root, its persisted-cell key) stays in CellScaffold.
//   the group survives, asked by endpoint    testIssuedRoleStatusSequenceAndNonceSurviveARestart
//   lost node ledger, window closed          testALostNodeLedgerAfterTheWindowFoundsNothingAndTouchesNoFile
//   lost node anchor, window open (G3)       testALostNodeAnchorInsideTheWindowIsNeverANewNode
//   recorded cell, file gone (G3)            testARecordedCellWithoutAFileIsStorageMissingAlsoInsideTheWindow
//   other unreadable files, fresh node       testAScaffoldWithNoStoredGroupCellsRegistersBothNamesAlsoWhenOtherFilesCannotBeRead
//   unreadable cell files                    testCellFilesThatCannotBeReadRefuseTheGroupAndAreNotReplaced
//   ledger unavailable is not empty          testANodeAnchorThatCannotBeReadRefusesEveryGroupAndMakesNothing
//   a stop on a refused group                testAConfiguredStopOnAGroupWhoseVaultFileIsGoneDoesNotFailStart
//   changed identities (G10)                 testAChangedCellOwnerOrCustodianFailsStartAndLeavesStorageUntouched
final class GroupHostRestartTests: GroupHostStartTestCase {

    /// purpose://candidate.informasjonssystemer-gruppeentitet.access-in-agreement
    /// The membership cell holds nothing and is in no ledger: a restart
    /// registers it again, and what a moderator proposed waits in the
    /// group's log and is decided through the new one.
    func testTheMembershipCellIsRegisteredAgainAndItsProposalsSurviveARestart() async throws {
        let stage = try await startStage()
        let moderator = await identity("moderator:mia", displayName: "Mia Moderator")
        try await amendThroughTheVault(stage, to: try await moderatedPolicy(stage, moderators: [moderator]))
        let cell = try await membershipCell(stage)
        let awaited12 = await admitToMembership(moderator, to: cell)
        XCTAssertEqual(awaited12, .signed)
        let student = await identity("student:ada", displayName: "Ada Student")
        let created = try await proposeAdmission(student, in: cell, as: moderator)

        let (restarted, report) = try await restartStage(stage)
        XCTAssertEqual(report.status(of: stage.definition.anchor), .ready)
        let again = try await membershipCell(restarted)
        XCTAssertFalse(again === cell)
        XCTAssertEqual(again.storedOwnerIdentity.uuid, restarted.group.storedOwnerIdentity.uuid)
        // The old Agreement was the old cell's: the moderator asks again and
        // the condition lets them in again.
        let awaited13 = await admitToMembership(moderator, to: again)
        XCTAssertEqual(awaited13, .signed)
        guard case .object(let mine) = try await again.get(
            keypath: GroupMembershipContract.proposalsMine, requester: moderator) else {
            return XCTFail("proposals.mine is not an object")
        }
        XCTAssertEqual(rows(mine[Proposal.records]).map { $0[Proposal.proposalID] }, [.string(created.proposalID)])
        activeGroup = restarted.group
        let decided = try await decideInMembership(created, in: again, as: moderator)
        XCTAssertEqual(decided[Proposal.status], .string("signed"))
        // Nobody else gets in after the restart either.
        let stranger = await identity("stranger", displayName: "En fremmed")
        let awaited14 = await admitToMembership(stranger, to: again)
        XCTAssertNotEqual(awaited14, .signed)
        let awaited15 = await admitToMembership(restarted.cellOwner, to: again)
        XCTAssertNotEqual(awaited15, .signed)
    }

    func testIssuedRoleStatusSequenceAndNonceSurviveARestart() async throws {
        let stage = try await startStage()
        let ada = try await identity("student:ada")
        let ola = try await identity("student:ola")
        let created = try await createProposal(try roleRequest(subject: ada), in: stage.group, as: stage.founder)
        let decided = try await decide(created, in: stage.group, as: stage.founder)
        guard case .string(let credentialID)? = decided[Proposal.resultRef] else {
            return XCTFail("no credential id: \(decided)")
        }
        let signedRecord = try XCTUnwrap(stage.group.currentLog.records.first { $0.proposal.proposalID == created.proposalID })
        let usedBundle = try JSONEncoder().encode(
            ApprovalBundle(proposal: signedRecord.proposal, approvals: signedRecord.approvals))
        let before = try await vaultState(stage.vault, as: stage.cellOwner)
        guard case .integer(let sequenceBefore)? = before[Field.statusSequence] else {
            return XCTFail("the vault names no status sequence")
        }
        let issuerDID = try await issuerDID(of: stage)
        let snapshot = try XCTUnwrap(stage.vault.persistedSnapshotData)
        let log = try XCTUnwrap(stage.group.persistedLogData)

        // A new process: nothing in memory, the status mirror empty, and the
        // definition the only thing the host is given.
        let (restarted, report) = try await restartStage(stage)
        XCTAssertEqual(report.status(of: stage.definition.anchor), .ready)
        let (group, vault) = (restarted.group, restarted.vault)
        XCTAssertFalse(vault === stage.vault, "the vault cell must be loaded from storage")
        XCTAssertFalse(group === stage.group, "the group cell must be loaded from storage")
        XCTAssertEqual(vault.uuid, stage.vault.uuid)
        XCTAssertEqual(group.uuid, stage.group.uuid)
        XCTAssertEqual(vault.persistedSnapshotData, snapshot, "restoring writes nothing")
        XCTAssertEqual(group.persistedLogData, log)

        var state = try await vaultState(vault, as: stage.cellOwner)
        XCTAssertEqual(state[Field.phase], .string("ready"))
        XCTAssertEqual(state[Field.journalCount], .integer(2))
        XCTAssertEqual(state[Field.statusSequence], .integer(sequenceBefore))
        XCTAssertEqual(state[Field.issuedCount], .integer(1))
        XCTAssertEqual(state[Field.issuerDID], .string(issuerDID))
        var status = await CredentialStatusRegistry.shared.status(issuerDID: issuerDID, credentialID: credentialID)
        XCTAssertEqual(status, .valid, "the restored vault offers its status list to the node")

        let admitted = await admit(stage.founder, to: group)
        XCTAssertEqual(admitted, .signed)
        var shown = try await groupState(group, as: stage.founder)
        XCTAssertEqual(shown[GroupState.phase], .string("ready"))
        XCTAssertEqual(shown[GroupState.rolesCount], .string("1 aktiv"))
        XCTAssertTrue(group.currentLog.isIntact())

        // The bundle used before the restart is still used.
        do {
            _ = try await sign(bundleJSON: usedBundle, payloadJSON: signedRecord.payloadJSON, in: vault, as: stage.cellOwner)
            XCTFail("a replayed bundle was signed after the restart")
        } catch OrganizationVaultError.nonceAlreadyUsed {
        } catch {
            XCTFail("a replayed bundle failed with \(error)")
        }

        // Revoking continues the status list from where it was.
        let revocation = try await createProposal(revokeRequest([credentialID]), in: group, as: stage.founder)
        let revoked = try await decide(revocation, in: group, as: stage.founder)
        XCTAssertEqual(revoked[Proposal.resultRef], .string(String(sequenceBefore + 1)))
        status = await CredentialStatusRegistry.shared.status(issuerDID: issuerDID, credentialID: credentialID)
        XCTAssertEqual(status, .revoked)
        _ = try await issueRoleThroughTheGroup(restarted, to: ola)
        shown = try await groupState(group, as: stage.founder)
        XCTAssertEqual(shown[GroupState.rolesCount], .string("1 aktiv, 1 trukket"))

        // A second restart reads what the first wrote, and the node still
        // knows the newest list it has seen: an older one is refused.
        let again = try await restartStage(restarted)
        state = try await vaultState(again.stage.vault, as: stage.cellOwner)
        XCTAssertEqual(state[Field.journalCount], .integer(4))
        XCTAssertEqual(state[Field.statusSequence], .integer(sequenceBefore + 1))
        XCTAssertEqual(again.stage.group.currentLog, group.currentLog)
        let marks = await CredentialStatusRegistry.shared.highWaterMarks()
        XCTAssertEqual(marks[issuerDID], sequenceBefore + 1)

        // A third process, asked as a client asks: by endpoint, before
        // anything in the test has looked the cells up. The endpoints give
        // the stored cells, loaded again, and they serve.
        let third = try await startNode([stage.definition])
        XCTAssertEqual(third.status(of: stage.definition.anchor), .ready)
        let groupByEndpoint = try await node.cell(named: stage.definition.names.group, as: stage.founder)
        let vaultByEndpoint = try await node.cell(named: stage.definition.names.vault, as: stage.cellOwner)
        let clientGroup = try XCTUnwrap(groupByEndpoint as? GroupEntityCell, "the group endpoint gives another cell")
        let clientVault = try XCTUnwrap(vaultByEndpoint as? OrganizationVaultCell, "the vault endpoint gives another cell")
        XCTAssertEqual(clientGroup.uuid, stage.group.uuid, "the group endpoint gives a new cell, not the stored one")
        XCTAssertEqual(clientVault.uuid, stage.vault.uuid, "the vault endpoint gives a new cell, not the stored one")
        XCTAssertFalse(clientGroup === again.stage.group)
        XCTAssertFalse(clientVault === again.stage.vault)
        let liveGroup = await liveGroup(stage.definition)
        let liveVault = await liveVault(stage.definition)
        XCTAssertTrue(liveGroup === clientGroup, "the endpoint and the host hold different group cells")
        XCTAssertTrue(liveVault === clientVault, "the endpoint and the host hold different vault cells")
        let clientAdmitted = await admit(stage.founder, to: clientGroup)
        XCTAssertEqual(clientAdmitted, .signed)
        shown = try await groupState(clientGroup, as: stage.founder)
        XCTAssertEqual(shown[GroupState.phase], .string("ready"))
        XCTAssertEqual(shown[GroupState.rolesCount], .string("1 aktiv, 1 trukket"))
        state = try await vaultState(clientVault, as: stage.cellOwner)
        XCTAssertEqual(state[Field.statusSequence], .integer(sequenceBefore + 1))
        let throughEndpoint = GroupStage(
            parties: stage.parties, definition: stage.definition, vault: clientVault, group: clientGroup,
            cellOwner: stage.cellOwner, founders: stage.founders, founder: stage.founder,
            nodeOwner: stage.nodeOwner, verifier: stage.verifier)
        let kari = try await identity("student:kari")
        _ = try await issueRoleThroughTheGroup(throughEndpoint, to: kari)
        shown = try await groupState(clientGroup, as: stage.founder)
        XCTAssertEqual(shown[GroupState.rolesCount], .string("2 aktive, 1 trukket"))
    }

    func testALostNodeLedgerAfterTheWindowFoundsNothingAndTouchesNoFile() async throws {
        let stage = try await startStage()
        let stored = storage.snapshot()

        // The node anchor is gone and the window has closed. The directory
        // cell is still in storage under the node owner's directory UUID, so
        // the ledger was taken away: nothing is founded, no new ledger is
        // started, and every group is refused.
        let anchorFile = anchorDirectory.appendingPathComponent(FileGroupNodeAnchorStore.fileName)
        let anchorBytes = try Data(contentsOf: anchorFile)
        try FileManager.default.removeItem(at: anchorFile)
        let report = try await startNode([stage.definition], now: FixtureGroup.afterGenesis)
        XCTAssertEqual(report.ledgerRefusal, .ledgerInvalid)
        XCTAssertEqual(report.status(of: stage.definition.anchor), .refused(.ledgerInvalid))
        XCTAssertNil(report.group(stage.definition.anchor)?.vaultCellUUID)
        let live = await liveVault(stage.definition)
        XCTAssertNil(live, "no vault cell was made")
        XCTAssertEqual(storage.snapshot(), stored, "a stored file was changed, removed or added")
        XCTAssertFalse(FileManager.default.fileExists(atPath: anchorFile.path), "a new node anchor was written")

        // With the anchor back, the same storage is the group again.
        try anchorBytes.write(to: anchorFile)
        let back = try await restartStage(stage, now: FixtureGroup.afterGenesis)
        XCTAssertEqual(back.report.status(of: stage.definition.anchor), .ready)
        XCTAssertEqual(back.stage.vault.uuid, stage.vault.uuid)
    }

    func testALostNodeAnchorInsideTheWindowIsNeverANewNode() async throws {
        // A founded group that has issued and revoked a role: its status
        // list is past its first sequence.
        let stage = try await startStage()
        let ada = try await identity("student:ada")
        let credentialID = try await issueRoleThroughTheGroup(stage, to: ada)
        let revoke = try await createProposal(revokeRequest([credentialID]), in: stage.group, as: stage.founder)
        _ = try await decide(revoke, in: stage.group, as: stage.founder)
        let directory = try XCTUnwrap(directoryCellUUID)
        XCTAssertEqual(
            directory,
            GroupDirectoryCell.uuid(forNodeOwnerFingerprint: try XCTUnwrap(nodeOwner.signingPublicKeyFingerprint)),
            "the directory cell is filed under the node owner's directory UUID")
        let stored = storage.snapshot()
        XCTAssertNotNil(stored[directory])

        // The node anchor file is lost (a container without its volume, or
        // the file deleted) while cell storage is intact, and the genesis
        // window is still open. This start and the next refuse: no new
        // ledger, no new cells under the group's names, no awaiting genesis.
        let anchorFile = anchorDirectory.appendingPathComponent(FileGroupNodeAnchorStore.fileName)
        let anchorBytes = try Data(contentsOf: anchorFile)
        try FileManager.default.removeItem(at: anchorFile)
        XCTAssertTrue(stage.definition.genesisIsOpen(now: FixtureGroup.duringGenesis))
        for what in ["the start after the anchor was lost", "the start after that"] {
            let report = try await startNode([stage.definition], now: FixtureGroup.duringGenesis)
            XCTAssertEqual(report.ledgerRefusal, .ledgerInvalid, what)
            XCTAssertEqual(report.status(of: stage.definition.anchor), .refused(.ledgerInvalid), what)
            XCTAssertNil(report.group(stage.definition.anchor)?.vaultCellUUID, what)
            let liveVaultCell = await liveVault(stage.definition)
            let liveGroupCell = await liveGroup(stage.definition)
            XCTAssertNil(liveVaultCell, "\(what): a vault cell answers at the group's name")
            XCTAssertNil(liveGroupCell, "\(what): a group cell answers at the group's name")
            XCTAssertNil(host.openedLedger, "\(what): a ledger was opened")
            XCTAssertEqual(storage.snapshot(), stored, "\(what): storage changed")
            XCTAssertFalse(FileManager.default.fileExists(atPath: anchorFile.path), "\(what): a new anchor was written")
        }

        // The anchor back: the same group, revocation and all.
        try anchorBytes.write(to: anchorFile)
        let back = try await restartStage(stage)
        XCTAssertEqual(back.report.status(of: stage.definition.anchor), .ready)
        XCTAssertEqual(back.stage.vault.uuid, stage.vault.uuid)
        XCTAssertEqual(back.stage.group.uuid, stage.group.uuid)
        let status = await CredentialStatusRegistry.shared.status(
            issuerDID: try await issuerDID(of: back.stage), credentialID: credentialID)
        XCTAssertEqual(status, .revoked)
    }

    func testARecordedCellWithoutAFileIsStorageMissingAlsoInsideTheWindow() async throws {
        let stage = try await startStage()
        let vaultBytes = try XCTUnwrap(storage.storedBytes(uuid: stage.vault.uuid))
        let groupBytes = try XCTUnwrap(storage.storedBytes(uuid: stage.group.uuid))

        // The vault's file is gone. The window is open, so an empty new vault
        // would otherwise wait for a genesis. This start and the next refuse.
        XCTAssertTrue(storage.remove(uuid: stage.vault.uuid))
        for what in ["the start after the file went", "the start after that"] {
            let before = Set(storage.storedUUIDs)
            let report = try await startNode([stage.definition])
            XCTAssertEqual(report.status(of: stage.definition.anchor), .refused(.storageMissing), what)
            XCTAssertNil(storage.storedBytes(uuid: stage.vault.uuid), "\(what): a file was made for the missing cell")
            let live = await liveVault(stage.definition)
            XCTAssertNil(live, "\(what): something answers at the vault's name")
            XCTAssertEqual(Set(storage.storedUUIDs), before, "\(what): a new cell was stored")
            // The group cell was there and is restored; a founder reads why.
            try await assertGroupRefusedEverywhere(
                stage.definition, .storageMissing, founder: stage.founder, cellOwner: stage.cellOwner)
            XCTAssertEqual(storage.storedBytes(uuid: stage.group.uuid), groupBytes, what)
        }

        // The group cell's file is the one gone.
        storage.replaceStoredBytes(uuid: stage.vault.uuid, with: vaultBytes)
        XCTAssertTrue(storage.remove(uuid: stage.group.uuid))
        var report = try await startNode([stage.definition])
        XCTAssertEqual(report.status(of: stage.definition.anchor), .refused(.storageMissing))
        XCTAssertNil(storage.storedBytes(uuid: stage.group.uuid))
        let liveGroupCell = await liveGroup(stage.definition)
        XCTAssertNil(liveGroupCell)
        XCTAssertEqual(storage.storedBytes(uuid: stage.vault.uuid), vaultBytes)

        // Both files back: the group.
        storage.replaceStoredBytes(uuid: stage.group.uuid, with: groupBytes)
        report = try await startNode([stage.definition])
        XCTAssertEqual(report.status(of: stage.definition.anchor), .ready)
    }

    func testAScaffoldWithNoStoredGroupCellsRegistersBothNamesAlsoWhenOtherFilesCannotBeRead() async throws {
        // A fresh node twice: once on empty storage, once on storage that
        // holds files of other cells that cannot be read. The second is
        // founded as the first: the node knows its groups from its own
        // ledger, and files it never recorded are not its business.
        var tornCopy: Data?
        for unreadable in [false, true] {
            if unreadable {
                storage = InMemoryCellStorage()
                await GroupStatusHighWaterMarks.resetBindingsForTesting(CredentialStatusRegistry.shared)
                anchorDirectory = FileManager.default.temporaryDirectory
                    .appendingPathComponent("group-host-restart-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: anchorDirectory, withIntermediateDirectories: true)
            }
            var planted: [String: Data] = [:]
            if unreadable {
                planted[UUID().uuidString] = Data("not a cell".utf8)
                planted[UUID().uuidString] = Data(repeating: 0xff, count: 96)
                // Another group's vault file, cut short as a torn write leaves it.
                planted[UUID().uuidString] = try XCTUnwrap(tornCopy)
                for (uuid, bytes) in planted {
                    storage.replaceStoredBytes(uuid: uuid, with: bytes)
                }
            }
            let stage = try await startStage(create: false)
            let names = [stage.definition.names.vault, stage.definition.names.group]
            let held = await resolvedNames(names)
            XCTAssertEqual(held, names, "unreadable: \(unreadable)")
            let report = try XCTUnwrap(lastReport)
            XCTAssertNil(report.ledgerRefusal, "unreadable: \(unreadable)")
            XCTAssertEqual(report.status(of: stage.definition.anchor), .awaitingGenesis, "unreadable: \(unreadable)")
            let state = try await vaultState(stage.vault, as: stage.cellOwner)
            XCTAssertEqual(state[Field.phase], .string("awaitingGenesis"), "unreadable: \(unreadable)")

            // The founders found the group, and a restart serves it.
            try await createGroupThroughTheGroupCell(stage)
            let restarted = try await restartStage(stage)
            XCTAssertEqual(restarted.report.status(of: stage.definition.anchor), .ready, "unreadable: \(unreadable)")
            let ada = try await identity("student:ada")
            _ = try await issueRoleThroughTheGroup(restarted.stage, to: ada)
            for (uuid, bytes) in planted {
                XCTAssertEqual(storage.storedBytes(uuid: uuid), bytes, "a file the node never recorded was changed")
            }
            if tornCopy == nil {
                let vaultFile = try XCTUnwrap(storage.storedBytes(uuid: stage.vault.uuid))
                tornCopy = Data(vaultFile.prefix(vaultFile.count / 2))
            }
        }
    }

    func testCellFilesThatCannotBeReadRefuseTheGroupAndAreNotReplaced() async throws {
        let stage = try await startStage()
        let stored = storage.snapshot()
        storage.isUnavailable = true
        let report = try await startNode([stage.definition])
        // Storage that does not answer cannot give the ledger either.
        XCTAssertEqual(report.status(of: stage.definition.anchor), .refused(.ledgerUnavailable))
        XCTAssertEqual(report.ledgerRefusal, .ledgerUnavailable)
        for name in [stage.definition.names.group, stage.definition.names.vault] {
            let live = await resolver.liveNamedCell(named: name)
            XCTAssertNil(live, "\(name) answered over an unreadable file")
        }
        storage.isUnavailable = false
        XCTAssertEqual(storage.snapshot(), stored, "nothing was written over files that could not be read")

        // Only the vault's file cannot be read: only the group is refused,
        // and the ledger is fine.
        clock.now = FixtureGroup.duringGenesis
        await CredentialStatusRegistry.shared.clear()
        try await boot(withLedger: false)
        front.failLoads(for: stage.vault.uuid, true)
        let partly = try await host.start(declared: [stage.definition])
        XCTAssertNil(partly.ledgerRefusal)
        XCTAssertEqual(partly.status(of: stage.definition.anchor), .refused(.cellStorageUnavailable))
        let live = await liveVault(stage.definition)
        XCTAssertNil(live)
        XCTAssertEqual(storage.snapshot(), stored)

        let restored = try await startNode([stage.definition])
        XCTAssertEqual(restored.status(of: stage.definition.anchor), .ready)
    }

    func testANodeAnchorThatCannotBeReadRefusesEveryGroupAndMakesNothing() async throws {
        let stage = try await startStage()
        let second = try await secondGroup()
        try await startNode([stage.definition, second.definition])
        let stored = storage.snapshot()

        // The anchor's directory is not there: a mount that is missing.
        let moved = anchorDirectory.appendingPathExtension("away")
        try FileManager.default.moveItem(at: anchorDirectory, to: moved)
        let report = try await startNode([stage.definition, second.definition])
        XCTAssertEqual(report.ledgerRefusal, .ledgerUnavailable)
        XCTAssertEqual(report.status(of: stage.definition.anchor), .refused(.ledgerUnavailable))
        XCTAssertEqual(report.status(of: second.definition.anchor), .refused(.ledgerUnavailable))
        for definition in [stage.definition, second.definition] {
            for name in [definition.names.group, definition.names.vault] {
                let live = await resolver.liveNamedCell(named: name)
                XCTAssertNil(live, "\(name) was given a cell with no ledger")
            }
        }
        XCTAssertEqual(storage.snapshot(), stored, "a start with no ledger wrote to cell storage")

        try FileManager.default.moveItem(at: moved, to: anchorDirectory)
        let back = try await startNode([stage.definition, second.definition])
        XCTAssertEqual(back.status(of: stage.definition.anchor), .ready)
        XCTAssertEqual(back.status(of: second.definition.anchor), .awaitingGenesis)
    }

    func testAConfiguredStopOnAGroupWhoseVaultFileIsGoneDoesNotFailStart() async throws {
        let stage = try await startStage()
        let reason = "Stopped by the operator: storage looks damaged."
        let vaultBytes = try XCTUnwrap(storage.storedBytes(uuid: stage.vault.uuid))
        XCTAssertTrue(storage.remove(uuid: stage.vault.uuid))
        let options = GroupStartOptions(configStops: [stage.definition.anchor: reason])
        var report = try await startNode([stage.definition], options: options)
        XCTAssertEqual(report.status(of: stage.definition.anchor), .refused(.storageMissing))
        XCTAssertEqual(report.group(stage.definition.anchor)?.configuredStop, true, "the stop is held all the same")
        // The same start again in the process.
        report = try await host.start(declared: [stage.definition], options: options)
        XCTAssertEqual(report.status(of: stage.definition.anchor), .refused(.storageMissing))
        XCTAssertNil(storage.storedBytes(uuid: stage.vault.uuid), "the stop made a vault cell")

        // With the file back, the group is there and stopped.
        storage.replaceStoredBytes(uuid: stage.vault.uuid, with: vaultBytes)
        report = try await startNode([stage.definition], options: options)
        XCTAssertEqual(report.status(of: stage.definition.anchor), .stopped)
    }

    func testAChangedCellOwnerOrCustodianFailsStartAndLeavesStorageUntouched() async throws {
        let stage = try await startStage()
        let ada = try await identity("student:ada")
        _ = try await issueRoleThroughTheGroup(stage, to: ada)
        // The control: the same storage with the right identities is the group.
        let control = try await restartStage(stage)
        XCTAssertEqual(control.report.status(of: stage.definition.anchor), .ready)
        let stored = storage.snapshot()
        let ledger = try currentLedger()
        let directory = try XCTUnwrap(directoryCellUUID)
        let anchorFile = anchorDirectory.appendingPathComponent(FileGroupNodeAnchorStore.fileName)
        let anchorBytes = try Data(contentsOf: anchorFile)
        let names = [stage.definition.names.group, stage.definition.names.vault]

        func assertStartFails(_ expected: GroupEntityRefusal, _ what: String, line: UInt = #line) async throws {
            let error = try await startNodeFailing([stage.definition], line: line)
            XCTAssertEqual(error, .group(stage.definition.anchor, expected), what, line: line)
            let resolved = await resolvedNames(names)
            XCTAssertEqual(resolved, [], what, line: line)
            XCTAssertNil(host.entry(for: stage.definition.anchor), what, line: line)
            // Nothing stored was changed and nothing was added; the ledger
            // in the stored directory cell and the node anchor are as they
            // were.
            XCTAssertEqual(storage.snapshot(), stored, "\(what): storage changed", line: line)
            XCTAssertEqual(try Data(contentsOf: anchorFile), anchorBytes, "\(what): the node anchor changed", line: line)
            let reloaded = try await storedLedger(directoryUUID: directory)
            XCTAssertEqual(reloaded, ledger, what, line: line)
        }

        // Another key under the custodian context than the definition names.
        _ = try await replaceIdentity(at: FixtureGroup.custodianContext)
        try await assertStartFails(.custodianKeyNotExpected, "a changed custodian identity")

        // Another key under the cell owner context.
        _ = try await replaceIdentity(at: FixtureGroup.identityContext)
        try await assertStartFails(.cellOwnerNotExpected, "a changed cell owner identity")
    }
}
