// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
import CellBaseTestSupport
@_spi(Testing) @_spi(CellRuntimeRecovery) @testable import CellBase

// G2, storage swapped under a valid anchor. Two groups on one node, both
// genuinely founded. Someone with the disk puts what group B stored under
// group A's UUIDs. B's bytes verify, under B's seal: what A's definition
// expects is A's seal, so A is refused, nothing is rewritten, and B keeps
// serving. Putting A's own bytes back gives A back.
//   B's sealed snapshot in A's vault file    testAnotherGroupsSealedVaultSnapshotUnderThisGroupsUUIDIsNotThisSeal
//   B's vault file under A's UUID            testAnotherGroupsVaultFileUnderThisGroupsUUIDIsRefused
//   B's log, or B's founding, in A's file    testAnotherGroupsLogUnderThisGroupsCellIsNotThisSeal
//   B's group cell file under A's UUID       testAnotherGroupsGroupCellFileUnderThisGroupsUUIDIsRefused
final class GroupStorageSwapTests: GroupHostStartTestCase {

    private struct TwoGroups {
        var a: GroupStage
        var b: GroupStage
        var both: [GroupDefinition]
        /// B's proposal that waits for approval.
        var waiting: CreatedProposal
    }

    /// Two groups founded on one node. B has issued a role and has a second
    /// proposal waiting.
    private func twoGroups() async throws -> TwoGroups {
        let first = try await startStage()
        let second = try await secondGroup()
        let both = [first.definition, second.definition]
        _ = try await startNode(both)
        let b = try await stageOnCurrentNode(
            parties: second.parties, definition: second.definition, verifier: first.verifier)
        try await createGroupThroughTheGroupCell(b)
        let ola = try await identity("student:ola")
        _ = try await issueRoleThroughTheGroup(b, to: ola)
        let kari = try await identity("student:kari")
        let waiting = try await createProposal(try roleRequest(subject: kari), in: b.group, as: b.founder)
        let a = try await stageOnCurrentNode(
            parties: first.parties, definition: first.definition, verifier: first.verifier)
        return TwoGroups(a: a, b: b, both: both, waiting: waiting)
    }

    /// A new process on the swapped storage: A is refused with `code` in the
    /// report, B is ready, the swapped file is left as it was found, and B
    /// still issues a role.
    private func assertOnlyARefused(
        _ groups: TwoGroups,
        _ code: GroupEntityRefusal,
        swappedUUID: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> GroupRegistrationReport {
        let swapped = try XCTUnwrap(storage.storedBytes(uuid: swappedUUID), file: file, line: line)
        let report = try await startNode(groups.both)
        XCTAssertEqual(report.status(of: groups.a.definition.anchor), .refused(code), file: file, line: line)
        XCTAssertEqual(report.status(of: groups.b.definition.anchor), .ready, file: file, line: line)
        XCTAssertNil(report.ledgerRefusal, file: file, line: line)
        XCTAssertEqual(storage.storedBytes(uuid: swappedUUID), swapped, "the swapped file was rewritten", file: file, line: line)
        let b = try await stageOnCurrentNode(
            parties: groups.b.parties, definition: groups.b.definition, verifier: groups.b.verifier)
        let student = try await identity("student:\(UUID().uuidString)")
        _ = try await issueRoleThroughTheGroup(b, to: student)
        return report
    }

    /// A new process on a group cell file that holds another group's log:
    /// the report, and the host's status of A before any call has reached
    /// A's group cell, already say `seal_not_expected`.
    private func assertReportedBeforeAnyCall(
        _ groups: TwoGroups,
        swappedUUID: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        _ = try await assertOnlyARefused(groups, .sealNotExpected, swappedUUID: swappedUUID, file: file, line: line)
        let status = await host.status(of: groups.a.definition.anchor)
        XCTAssertEqual(status, .refused(.sealNotExpected), file: file, line: line)
    }

    /// Puts A's own bytes back: a new process serves A again, with what A
    /// held before the swap.
    private func assertPutBackServes(
        _ groups: TwoGroups,
        uuid: String,
        original: Data,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        storage.replaceStoredBytes(uuid: uuid, with: original)
        let report = try await startNode(groups.both)
        XCTAssertEqual(report.status(of: groups.a.definition.anchor), .ready, file: file, line: line)
        let a = try await stageOnCurrentNode(
            parties: groups.a.parties, definition: groups.a.definition, verifier: groups.a.verifier)
        let admitted = await admit(a.founder, to: a.group)
        XCTAssertEqual(admitted, .signed, file: file, line: line)
        let state = try await groupState(a.group, as: a.founder)
        XCTAssertEqual(state[GroupState.phase], .string("ready"), file: file, line: line)
        XCTAssertEqual(state[GroupState.rolesCount], .string("0 aktive"), "A holds B's roles", file: file, line: line)
    }

    /// The cell file of `cell` with its UUID changed to `uuid`, placed under
    /// `uuid`: someone with the disk who also edits the file.
    private func placeRekeyed<T: GeneralCell>(_ cell: T, as type: T.Type, under uuid: String) throws {
        let encoded = try JSONEncoder().encode(cell)
        var object = try XCTUnwrap(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object["uuid"] = uuid
        let rekeyed = try JSONDecoder().decode(T.self, from: try JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(rekeyed.uuid, uuid)
        try storage.storeCell(cellName: String(describing: T.self), cell: rekeyed, uuid: uuid)
    }

    /// The group cell of A as a founder reads it after a swap: refused with
    /// `code`, showing nothing else, and taking no proposal.
    private func assertGroupCellRefused(
        _ groups: TwoGroups,
        _ code: GroupEntityRefusal,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let found = await liveGroup(groups.a.definition)
        let group = try XCTUnwrap(found, "A's group cell is not registered", file: file, line: line)
        let admitted = await admit(groups.a.founder, to: group)
        XCTAssertEqual(admitted, .signed, file: file, line: line)
        let state = try await groupState(group, as: groups.a.founder)
        assertGroupRefused(state, code, file: file, line: line)
        let student = try await identity("student:\(UUID().uuidString)")
        let roleValue = ValueType.object(try roleRequest(subject: student))
        await assertGroupError(.notReady(code), "proposal.create on a swapped group cell", file: file, line: line) {
            try await group.set(keypath: GroupEntityContract.proposalCreate, value: roleValue, requester: groups.a.founder)
        }
        await assertGroupError(.notReady(code), "log of a swapped group cell", file: file, line: line) {
            try await group.get(keypath: GroupEntityContract.log, requester: groups.a.founder)
        }
    }

    // MARK: The vault cell

    func testAnotherGroupsSealedVaultSnapshotUnderThisGroupsUUIDIsNotThisSeal() async throws {
        let groups = try await twoGroups()
        let (a, b) = (groups.a, groups.b)
        let original = try XCTUnwrap(storage.storedBytes(uuid: a.vault.uuid))
        // B's snapshot is genuinely sealed: B's founders signed it, and B's
        // own definition restores it.
        let sealedForB = try XCTUnwrap(b.vault.persistedSnapshotData)
        XCTAssertNotEqual(sealedForB, a.vault.persistedSnapshotData)

        // A's vault file, A's UUID and A's cell owner; B's snapshot inside.
        try await rewriteStoredSnapshot(of: a.vault) { _ in sealedForB }
        _ = try await assertOnlyARefused(groups, .sealNotExpected, swappedUUID: a.vault.uuid)
        try await assertGroupRefusedEverywhere(
            a.definition, .sealNotExpected, founder: a.founder, cellOwner: a.cellOwner)
        // Nothing of B's reaches A's reader, and A's vault signs nothing.
        let foundVault = await liveVault(a.definition)
        let vault = try XCTUnwrap(foundVault)
        await assertVaultError(.notReady(.sealNotExpected), "ledger of a swapped vault") {
            try await vault.get(keypath: OrganizationVaultCellContract.ledger, requester: a.cellOwner)
        }

        try await assertPutBackServes(groups, uuid: a.vault.uuid, original: original)
    }

    func testAnotherGroupsVaultFileUnderThisGroupsUUIDIsRefused() async throws {
        let groups = try await twoGroups()
        let (a, b) = (groups.a, groups.b)
        let original = try XCTUnwrap(storage.storedBytes(uuid: a.vault.uuid))
        let filedForB = try XCTUnwrap(storage.storedBytes(uuid: b.vault.uuid))

        // B's vault file as it is, under A's UUID. Stored cell bytes are
        // sealed to the UUID they were written under, so they do not open
        // under another one: unreadable, never taken for A's vault.
        storage.replaceStoredBytes(uuid: a.vault.uuid, with: filedForB)
        _ = try await assertOnlyARefused(groups, .cellStorageUnavailable, swappedUUID: a.vault.uuid)
        var live = await liveVault(a.definition)
        XCTAssertNil(live, "a vault cell was registered for A from B's file")
        try await assertPutBackServes(groups, uuid: a.vault.uuid, original: original)

        // B's vault file edited to carry A's UUID: B's cell owner is not the
        // one A's definition names.
        try placeRekeyed(b.vault, as: OrganizationVaultCell.self, under: a.vault.uuid)
        _ = try await assertOnlyARefused(groups, .cellOwnerNotExpected, swappedUUID: a.vault.uuid)
        live = await liveVault(a.definition)
        XCTAssertNil(live, "a vault cell was registered for A from B's file")
        try await assertPutBackServes(groups, uuid: a.vault.uuid, original: original)
    }

    // MARK: The group cell

    func testAnotherGroupsLogUnderThisGroupsCellIsNotThisSeal() async throws {
        let groups = try await twoGroups()
        let (a, b) = (groups.a, groups.b)
        let original = try XCTUnwrap(storage.storedBytes(uuid: a.group.uuid))
        let logOfB = try XCTUnwrap(b.group.persistedLogData)
        XCTAssertTrue(b.group.currentLog.isIntact())

        // A's group cell file with B's whole log: an intact chain whose
        // genesis names B's seal.
        try await rewriteStoredLog(of: a.group, to: logOfB)
        try await assertReportedBeforeAnyCall(groups, swappedUUID: a.group.uuid)
        try await assertGroupCellRefused(groups, .sealNotExpected)
        let kept = try await storedGroupCell(uuid: a.group.uuid).persistedLogData
        XCTAssertEqual(kept, logOfB, "the swapped log was rewritten")
        try await assertPutBackServes(groups, uuid: a.group.uuid, original: original)

        // B's log cut back to its founding: no proposal of B's, only the
        // genesis event, which names B's seal.
        let eventsOfB = b.group.currentLog.events
        let genesisIndex = try XCTUnwrap(eventsOfB.firstIndex { $0.kind == GroupProposalEventKind.genesis })
        let foundingOfB = GroupProposalLog(records: [], events: Array(eventsOfB[...genesisIndex]))
        XCTAssertTrue(foundingOfB.isIntact())
        let afterPutBack = await liveGroup(a.definition)
        try await rewriteStoredLog(of: try XCTUnwrap(afterPutBack), to: try JSONEncoder().encode(foundingOfB))
        try await assertReportedBeforeAnyCall(groups, swappedUUID: a.group.uuid)
        try await assertGroupCellRefused(groups, .sealNotExpected)
        try await assertPutBackServes(groups, uuid: a.group.uuid, original: original)

        // A's own log, with B's waiting proposal appended under an intact
        // chain: A's genesis, B's proposal.
        var mixed = try await storedLog(of: a.group)
        let foreign = try XCTUnwrap(b.group.currentLog.records.first { $0.proposal.proposalID == groups.waiting.proposalID })
        XCTAssertEqual(foreign.status, .pending)
        mixed.records.append(foreign)
        try mixed.append(
            GroupProposalEventKind.created,
            proposalID: foreign.proposal.proposalID,
            actorUUID: b.founder.uuid,
            detail: "",
            now: clock.now)
        XCTAssertTrue(mixed.isIntact())
        let mixedBytes = try JSONEncoder().encode(mixed)
        let foundGroup = await liveGroup(a.definition)
        let restored = try XCTUnwrap(foundGroup)
        try await rewriteStoredLog(of: restored, to: mixedBytes)
        try await assertReportedBeforeAnyCall(groups, swappedUUID: a.group.uuid)
        try await assertGroupCellRefused(groups, .sealNotExpected)
        try await assertPutBackServes(groups, uuid: a.group.uuid, original: original)
    }

    func testAnotherGroupsGroupCellFileUnderThisGroupsUUIDIsRefused() async throws {
        let groups = try await twoGroups()
        let (a, b) = (groups.a, groups.b)
        let original = try XCTUnwrap(storage.storedBytes(uuid: a.group.uuid))
        let filedForB = try XCTUnwrap(storage.storedBytes(uuid: b.group.uuid))

        // B's group cell file as it is, under A's UUID: unreadable there.
        storage.replaceStoredBytes(uuid: a.group.uuid, with: filedForB)
        _ = try await assertOnlyARefused(groups, .cellStorageUnavailable, swappedUUID: a.group.uuid)
        try await assertPutBackServes(groups, uuid: a.group.uuid, original: original)

        // B's group cell file edited to carry A's UUID.
        try placeRekeyed(b.group, as: GroupEntityCell.self, under: a.group.uuid)
        _ = try await assertOnlyARefused(groups, .cellOwnerNotExpected, swappedUUID: a.group.uuid)
        try await assertPutBackServes(groups, uuid: a.group.uuid, original: original)
    }
}
