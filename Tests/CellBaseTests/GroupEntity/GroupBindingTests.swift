// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
import CellBaseTestSupport
@_spi(Testing) @_spi(CellRuntimeRecovery) @testable import CellBase

// What selects a group after a start (design §4 "How an instance finds its
// group", G8, G13). Nothing in storage selects the group; what storage says
// about it can only refuse.
//   another group's anchor in a cell file    testACellFileThatNamesAnotherGroupRefusesOnlyThatGroup
//   the ledger decides the cells             testACellOfTheGroupThatTheLedgerDoesNotNameIsNotRestored
//   stored cells, no ledger, head anchored   testStoredCellsWithoutTheirNodeLedgerAreNeverFoundedOver
final class GroupBindingTests: GroupHostStartTestCase {

    /// An external anchor that keeps the last head published to it.
    private final class HeldHead: GroupLedgerHeadAnchoring, @unchecked Sendable {
        private let lock = NSLock()
        private var head: GroupLedgerHead?

        func publish(_ head: GroupLedgerHead) async throws {
            hold(head)
        }

        func latest() async throws -> GroupLedgerHead? {
            held()
        }

        private func hold(_ next: GroupLedgerHead) {
            lock.lock(); defer { lock.unlock() }
            head = next
        }

        private func held() -> GroupLedgerHead? {
            lock.lock(); defer { lock.unlock() }
            return head
        }
    }

    func testACellFileThatNamesAnotherGroupRefusesOnlyThatGroup() async throws {
        let stage = try await startStage()
        let second = try await secondGroup()
        try await startNode([stage.definition, second.definition])
        let restarted = try await stageOnCurrentNode(
            parties: stage.parties, definition: stage.definition, verifier: stage.verifier)
        let ada = try await identity("student:ada")
        _ = try await issueRoleThroughTheGroup(restarted, to: ada)
        let stored = try await storedGroupCell(uuid: restarted.group.uuid)
        XCTAssertEqual(stored.storedGroupAnchorID, stage.definition.anchor.id, "the cell file names its group")

        // Someone with the disk writes the second group's anchor into the
        // first group's cell file.
        try await rewriteStoredGroupField(of: restarted.group, "groupAnchorID", to: second.definition.anchor.id)
        let report = try await startNode([stage.definition, second.definition])
        XCTAssertEqual(report.status(of: stage.definition.anchor), .refused(.groupBindingMismatch))
        XCTAssertEqual(report.status(of: second.definition.anchor), .awaitingGenesis, "the other group is not touched")
        let found = await liveGroup(stage.definition)
        let group = try XCTUnwrap(found)
        // A cell that is not bound to its group admits nobody, founders
        // included, and nothing is proposed through it.
        let admitted = await admit(stage.founder, to: group)
        XCTAssertEqual(admitted, .rejected, "a founder was admitted to a cell that names another group")
        do {
            _ = try await createProposal(try roleRequest(subject: ada), in: group, as: stage.founder)
            XCTFail("a proposal went through a cell that names another group")
        } catch is CellAuthorizationError {
        } catch let error as GroupEntityCellError {
            XCTAssertEqual(error, .notReady(.groupBindingMismatch))
        }
        let status = await host.status(of: stage.definition.anchor)
        XCTAssertEqual(status, .refused(.groupBindingMismatch))
        // The anchor in the file did not make the cell the second group's.
        XCTAssertNotEqual(host.entry(for: second.definition.anchor)?.state.groupCellUUID, restarted.group.uuid)

        // With the file's anchor as it was, the group serves.
        try await rewriteStoredGroupField(of: restarted.group, "groupAnchorID", to: stage.definition.anchor.id)
        let back = try await startNode([stage.definition, second.definition])
        XCTAssertEqual(back.status(of: stage.definition.anchor), .ready)
    }

    func testACellOfTheGroupThatTheLedgerDoesNotNameIsNotRestored() async throws {
        let stage = try await startStage()
        // A second vault cell file with the group's owner, put in storage by
        // someone with the disk: a copy of the real one under another UUID.
        let decoy = try await storedVaultCell(uuid: stage.vault.uuid)
        let copied = try JSONSerialization.jsonObject(with: try JSONEncoder().encode(decoy)) as? [String: Any]
        var object = try XCTUnwrap(copied)
        let decoyUUID = UUID().uuidString.lowercased()
        object["uuid"] = decoyUUID
        let rewritten = try JSONDecoder().decode(
            OrganizationVaultCell.self, from: try JSONSerialization.data(withJSONObject: object))
        try storage.storeCell(
            cellName: String(describing: OrganizationVaultCell.self), cell: rewritten, uuid: rewritten.uuid)

        let (restarted, report) = try await restartStage(stage)
        XCTAssertEqual(report.status(of: stage.definition.anchor), .ready)
        XCTAssertEqual(restarted.vault.uuid, stage.vault.uuid, "the ledger's cell is the vault, not the copy")
        XCTAssertEqual(report.group(stage.definition.anchor)?.vaultCellUUID, stage.vault.uuid)
    }

    func testStoredCellsWithoutTheirNodeLedgerAreNeverFoundedOver() async throws {
        let anchor = HeldHead()
        ledgerAnchoring = .external(anchor)
        let stage = try await startStage()
        let directory = try XCTUnwrap(directoryCellUUID)
        let published = try await anchor.latest()
        XCTAssertEqual(published, try currentLedger().head, "every append is published")

        // The node ledger and the node anchor file are gone; both cells are
        // still in storage and the genesis window is open. The anchored head
        // says a ledger existed, so nothing is founded over the cells, at
        // this start or the next.
        XCTAssertTrue(storage.remove(uuid: directory))
        for file in try FileManager.default.contentsOfDirectory(at: anchorDirectory, includingPropertiesForKeys: nil) {
            try FileManager.default.removeItem(at: file)
        }
        for what in ["the start without the ledger", "the start after that"] {
            let before = storage.snapshot()
            let report = try await startNode([stage.definition])
            XCTAssertEqual(report.ledgerRefusal, .ledgerInvalid, what)
            XCTAssertEqual(report.status(of: stage.definition.anchor), .refused(.ledgerInvalid), what)
            let vault = await liveVault(stage.definition)
            XCTAssertNil(vault, "\(what): a vault serves without its ledger")
            XCTAssertEqual(storage.snapshot(), before, "\(what): storage was written")
            let anchorFiles = try FileManager.default.contentsOfDirectory(atPath: anchorDirectory.path)
            XCTAssertEqual(anchorFiles, [], "\(what): a node anchor was written")
        }
    }
}
