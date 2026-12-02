// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
import CellBaseTestSupport
@_spi(Testing) @_spi(CellRuntimeRecovery) @testable import CellBase

// What a start leaves when storage fails under it, and what it makes of
// storage someone has changed (design §6 "Crash during creation", G2, G3,
// G11, G16).
//   crash points while founding              testEveryWriteThatFailsWhileANodeIsFoundedLeavesAStartThatCanBeRepeated
//   a write that is not kept                 testAWriteStorageReportsAndDoesNotKeepIsNeverTakenAsStored
//   founded, active not recorded             testAFoundingTheLedgerDidNotRecordIsCaughtUpAtTheNextStart
//   tampered ledger                          testALedgerFileThatWasDamagedCutBackOrReSignedRefusesEveryGroup
final class GroupPersistenceTests: GroupHostStartTestCase {

    /// A node with nothing stored: new storage and a new node anchor.
    private func freshNode() async throws {
        storage = InMemoryCellStorage()
        await GroupStatusHighWaterMarks.resetBindingsForTesting(CredentialStatusRegistry.shared)
        anchorDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("group-persistence-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: anchorDirectory, withIntermediateDirectories: true)
    }

    func testEveryWriteThatFailsWhileANodeIsFoundedLeavesAStartThatCanBeRepeated() async throws {
        let parties = try await makeParties()
        let definition = try groupDefinition(parties)
        var sawEveryWriteSucceed = false
        for allowed in 0..<12 {
            let what = "writes fail after \(allowed)"
            try await freshNode()
            storage.failWrites(afterSuccessfulWrites: allowed)
            let first = try await startNode([definition])
            storage.failWrites = false
            let firstStatus = first.status(of: definition.anchor)
            if firstStatus == .awaitingGenesis {
                sawEveryWriteSucceed = true
            } else {
                // Refused with a fixed code, never served half made.
                guard case .refused(let code)? = firstStatus else {
                    XCTFail("\(what): \(String(describing: firstStatus))")
                    continue
                }
                XCTAssertTrue(
                    [.ledgerUnavailable, .cellStorageUnavailable].contains(code), "\(what): \(code.rawValue)")
                let live = await liveVault(definition)
                XCTAssertNil(live, "\(what): a vault serves for a refused founding")
            }
            let kept = Set(storage.storedUUIDs)

            // The next start finds a node it can go on from: the group waits
            // for its founders, its recorded cells are in storage, and
            // nothing stored before was taken away.
            let second = try await startNode([definition])
            XCTAssertEqual(second.status(of: definition.anchor), .awaitingGenesis, what)
            XCTAssertNil(second.ledgerRefusal, what)
            XCTAssertTrue(kept.isSubset(of: Set(storage.storedUUIDs)), "\(what): a stored file was removed")
            let cells = try XCTUnwrap(try ledgerView().group(definition.anchor)?.cells, what)
            XCTAssertNotNil(storage.storedBytes(uuid: cells.vaultCellUUID), what)
            XCTAssertNotNil(storage.storedBytes(uuid: cells.groupCellUUID), what)
            if firstStatus == .awaitingGenesis {
                XCTAssertEqual(first.group(definition.anchor)?.vaultCellUUID, cells.vaultCellUUID, "\(what): founded again")
            }
        }
        XCTAssertTrue(sawEveryWriteSucceed, "the matrix never reached a start whose writes all went through")
    }

    func testAWriteStorageReportsAndDoesNotKeepIsNeverTakenAsStored() async throws {
        let parties = try await makeParties()
        let definition = try groupDefinition(parties)
        // Storage says it took every write and keeps none: the read-back
        // finds nothing, and nothing is taken as stored.
        try await boot(withLedger: false)
        front.dropWrites = true
        let report = try await host.start(declared: [definition])
        XCTAssertEqual(report.ledgerRefusal, .ledgerUnavailable)
        XCTAssertEqual(report.status(of: definition.anchor), .refused(.ledgerUnavailable))
        XCTAssertGreaterThan(front.droppedWrites, 0)
        let anchor = await anchorStore.load()
        XCTAssertEqual(anchor, GroupNodeAnchorLookup.none, "the node anchor names a ledger that was never stored")

        // The same with the ledger stored and the cells' writes dropped.
        let next = try await startNode([])
        XCTAssertNil(next.ledgerRefusal)
        front.dropWrites = true
        let refused = try await host.start(declared: [definition])
        XCTAssertEqual(refused.status(of: definition.anchor), .refused(.cellStorageUnavailable))
        XCTAssertNil(try ledgerView().group(definition.anchor)?.cells, "cells storage does not hold were recorded")
        front.dropWrites = false
        let again = try await startNode([definition])
        XCTAssertEqual(again.status(of: definition.anchor), .awaitingGenesis)
    }

    func testAFoundingTheLedgerDidNotRecordIsCaughtUpAtTheNextStart() async throws {
        let stage = try await startStage(create: false)
        let directory = try XCTUnwrap(directoryCellUUID)
        // The ledger cannot be written while the founders seal the group.
        front.failWrites(for: directory, true)
        try await createGroupThroughTheGroupCell(stage)
        XCTAssertEqual(try currentLedger().records.map(\.kind), [.cells], "the active record was not written")
        let status = await host.status(of: stage.definition.anchor)
        XCTAssertEqual(status, .ready)

        // The next start finds the sealed vault and records what happened.
        let (restarted, report) = try await restartStage(stage)
        XCTAssertEqual(report.status(of: stage.definition.anchor), .ready)
        XCTAssertEqual(try ledgerView().records.map(\.kind), [.cells, .active])
        XCTAssertEqual(host.entry(for: stage.definition.anchor)?.state.genesisRecorded, true)
        XCTAssertNil(host.entry(for: stage.definition.anchor)?.state.genesisOpenUntil, "the window is closed for good")

        // From now on a vault file that lost its snapshot is not a group to
        // found again, inside the window too.
        try await rewriteStoredSnapshot(of: restarted.vault) { _ in nil }
        let emptied = try await startNode([stage.definition])
        XCTAssertEqual(emptied.status(of: stage.definition.anchor), .refused(.snapshotMissing))
    }

    func testALedgerFileThatWasDamagedCutBackOrReSignedRefusesEveryGroup() async throws {
        let stage = try await startStage(create: false)
        let second = try await secondGroup()
        try await startNode([stage.definition, second.definition])
        let directory = try XCTUnwrap(directoryCellUUID)
        let olderLedgerBytes = try XCTUnwrap(storage.storedBytes(uuid: directory))
        let restarted = try await stageOnCurrentNode(
            parties: stage.parties, definition: stage.definition, verifier: stage.verifier)
        try await createGroupThroughTheGroupCell(restarted)
        let goodBytes = try XCTUnwrap(storage.storedBytes(uuid: directory))
        XCTAssertNotEqual(goodBytes, olderLedgerBytes)
        let both = [stage.definition, second.definition]

        func assertEveryGroupRefused(_ expected: GroupEntityRefusal, _ what: String, line: UInt = #line) async throws {
            let before = storage.snapshot()
            let report = try await startNode(both)
            XCTAssertEqual(report.ledgerRefusal, expected, what, line: line)
            for definition in both {
                XCTAssertEqual(report.status(of: definition.anchor), .refused(expected), what, line: line)
                let live = await liveVault(definition)
                XCTAssertNil(live, "\(what): a vault serves on a ledger that was refused", line: line)
            }
            XCTAssertEqual(storage.snapshot(), before, "\(what): a refused start wrote to storage", line: line)
        }

        // Bytes that do not decode: the ledger cannot be read.
        try storage.flipByte(uuid: directory, at: 60)
        try await assertEveryGroupRefused(.ledgerUnavailable, "a damaged ledger file")

        // The file from before the active record: the node anchor knows a
        // newer head, so the ledger was cut back.
        storage.replaceStoredBytes(uuid: directory, with: olderLedgerBytes)
        try await assertEveryGroupRefused(.ledgerInvalid, "a ledger cut back to an older head")

        // A ledger signed by a key that is not the node owner's.
        storage.replaceStoredBytes(uuid: directory, with: goodBytes)
        try await startNode(both)
        let cell = try XCTUnwrap(host.openedLedger?.cell)
        let stranger = try await identity("not-the-node-owner")
        let strangerKey = try descriptor(stranger)
        let signature = try await stranger.sign(data: try GroupLedger.emptySigningData(nodeKey: strangerKey))
        let foreign = try GroupLedger.empty(nodeKey: strangerKey, signature: try XCTUnwrap(signature))
        let encoded = try JSONEncoder().encode(cell)
        var object = try XCTUnwrap(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object["ledger"] = try JSONSerialization.jsonObject(with: try JSONEncoder().encode(foreign))
        let rewritten = try JSONDecoder().decode(
            GroupDirectoryCell.self, from: try JSONSerialization.data(withJSONObject: object))
        try storage.storeCell(cellName: String(describing: GroupDirectoryCell.self), cell: rewritten, uuid: directory)
        try await assertEveryGroupRefused(.ledgerInvalid, "a ledger under another key")

        // The file as it was: both groups again.
        storage.replaceStoredBytes(uuid: directory, with: goodBytes)
        let back = try await startNode(both)
        XCTAssertEqual(back.status(of: stage.definition.anchor), .ready)
        XCTAssertEqual(back.status(of: second.definition.anchor), .awaitingGenesis)
    }
}
