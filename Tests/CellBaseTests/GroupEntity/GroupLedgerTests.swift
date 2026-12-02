// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
@testable import CellBase

// The node ledger (guarantees G3, G16, G18).
//   signed and chained                    testAppendsChainUnderASignedHead, testEmptyLedger...
//   truncated                             testTruncation...
//   reordered                             testReordering...
//   forged or altered record              testForgedOrAlteredRecord...
//   a head known from elsewhere           testAKnownHead...
//   records this build does not take      testRecordShape..., testSteps...
//   ledger unavailable is not empty       testLedgerUnavailableIsNotEmpty
//   recorded cell, file gone, window open testRecordedCellWhoseFileIsGone...
//   receipt                               testReceipt...
//   one writer                            testConcurrentAppends..., testARecordCountsOnlyAfterItIsStored,
//                                         testASecondWriter..., testAWriteWhoseOutcomeIsNotKnown...
//   a ledger group needs its record       testCellsOfALedgerGroupNeedItsDefinitionInTheLedger
//   a definition this build cannot read   testADefinitionThisBuildDoesNotAccept...
//   time never moves back                 testTimeNeverMovesBackAlongTheChain
//   plan and append agree                 testStartPlanGivesGenesisOnlyWhereTheLedgerTakesTheCells
//   a creator's limit                     testWhatCountsAgainstACreatorsLimit
final class GroupLedgerTests: GroupEntityPureTestCase {

    let node = GroupLedgerTestNode("node-owner", uuid: "0D9A0000-0000-4000-8000-00000000A0DE")
    let mallory = GroupLedgerTestNode("mallory", uuid: "0D9A0000-0000-4000-8000-0000000BAD00")
    let t0 = FixtureGroup.duringGenesis
    let groupCell = "5C0FFA1D-0000-4000-8000-000000000001"
    let vaultCell = "5C0FFA1D-0000-4000-8000-000000000002"
    let stopReason = "Key rotation under way"

    // MARK: Helpers

    private func pinned() async throws -> GroupDefinition {
        try makeDefinition(try await makeParties())
    }

    /// A definition for the ledger: declared or created at runtime.
    private func ledgerDefinition(slug: String = "another-group", displayName: String = "Another group") async throws -> GroupDefinition {
        try await makeOtherDefinition(slug: slug, displayName: displayName).with(trust: .nodeLedger)
    }

    private func append(_ ledger: GroupLedger, _ entry: GroupLedgerEntry, at offset: TimeInterval = 0,
                        actor: IdentityPublicKeyDescriptor? = nil) throws -> GroupLedger {
        try GroupLedgerForge.appending(ledger, entry, node: node, actor: actor, now: t0.addingTimeInterval(offset))
    }

    /// A group from a start-time file, founded: its cells and `active`.
    private func founded(_ definition: GroupDefinition) throws -> GroupLedger {
        var ledger = try GroupLedgerForge.empty(node)
        ledger = try append(ledger, .cells(of: definition, groupCellUUID: groupCell, vaultCellUUID: vaultCell), at: 1)
        ledger = try append(ledger, .active(definition), at: 2)
        return ledger
    }

    private func verdict(_ ledger: GroupLedger, knownHeads: [GroupLedgerHead] = []) -> GroupLedgerVerdict {
        verifyGroupLedger(records: ledger.records, head: ledger.head, nodeKey: node.descriptor, knownHeads: knownHeads)
    }

    private func view(_ ledger: GroupLedger, file: StaticString = #filePath, line: UInt = #line) throws -> GroupLedgerView {
        guard case .verified(let view) = ledger.read(nodeKey: node.descriptor) else {
            XCTFail("the ledger does not verify", file: file, line: line)
            throw GroupLedgerError.notValid(.brokenChain)
        }
        return view
    }

    private func assertRefused(
        _ expected: GroupLedgerRefusal, _ ledger: GroupLedger, _ entry: GroupLedgerEntry, at offset: TimeInterval = 0,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertThrowsError(try append(ledger, entry, at: offset), file: file, line: line) { error in
            XCTAssertEqual(error as? GroupLedgerError, .refused(expected), file: file, line: line)
        }
    }

    // MARK: Signed and chained

    func testEmptyLedgerIsSignedByTheNode() throws {
        let ledger = try GroupLedgerForge.empty(node)
        XCTAssertEqual(ledger.records, [])
        XCTAssertEqual(ledger.head.sequence, 0)
        XCTAssertEqual(ledger.head.headHash, GroupLedger.originHash)
        XCTAssertEqual(GroupLedger.originHash.count, 32)
        XCTAssertEqual(verdict(ledger), .valid)
        XCTAssertEqual(try view(ledger).anchors, [])

        // Another key's signature does not start a ledger for this node.
        XCTAssertThrowsError(try GroupLedger.empty(
            nodeKey: node.descriptor,
            signature: mallory.sign(try GroupLedger.emptySigningData(nodeKey: node.descriptor)))
        ) { XCTAssertEqual($0 as? GroupLedgerError, .signatureRefused) }

        // An empty ledger another key signed is not this node's.
        let theirs = try GroupLedgerForge.empty(mallory)
        XCTAssertEqual(verdict(theirs), .unknownNodeKey)
        // The display name of the node key is a label, not part of the key.
        var relabelled = node.descriptor
        relabelled.displayName = "Renamed node"
        XCTAssertEqual(verifyGroupLedger(records: [], head: ledger.head, nodeKey: relabelled), .valid)
        // The identity is part of it.
        var otherIdentity = node.descriptor
        otherIdentity.uuid = mallory.descriptor.uuid
        XCTAssertEqual(verifyGroupLedger(records: [], head: ledger.head, nodeKey: otherIdentity), .unknownNodeKey)
    }

    func testAppendsChainUnderASignedHead() async throws {
        let definition = try await pinned()
        var ledger = try founded(definition)
        ledger = try append(ledger, .stopped(definition.anchor, reason: stopReason), at: 3)
        ledger = try append(ledger, .resumed(definition.anchor), at: 4)

        XCTAssertEqual(ledger.records.map(\.sequence), [1, 2, 3, 4])
        XCTAssertEqual(ledger.records.map(\.kind), [.cells, .active, .stopped, .resumed])
        XCTAssertEqual(ledger.records[0].previousRecordHash, GroupLedger.originHash)
        for index in 1..<ledger.records.count {
            XCTAssertEqual(ledger.records[index].previousRecordHash, try ledger.records[index - 1].recordHash())
        }
        XCTAssertEqual(ledger.head.sequence, 4)
        XCTAssertEqual(ledger.head.headHash, try ledger.records[3].recordHash())
        XCTAssertTrue(ledger.head.signatureIsValid())
        XCTAssertEqual(ledger.records[0].createdAt, "2026-12-02T12:00:01Z")
        XCTAssertEqual(ledger.records[0].actor, node.descriptor)
        XCTAssertEqual(verdict(ledger), .valid)

        // The cells record is bound to the definition it was made for.
        XCTAssertEqual(ledger.records[0].definitionHash, try definition.definitionHash())
        XCTAssertEqual(ledger.records[0].sealHash, try definition.expectedSealHash())
        XCTAssertNil(ledger.records[0].definition)
        XCTAssertEqual(ledger.records[0].groupCellUUID, groupCell)
        XCTAssertEqual(ledger.records[0].vaultCellUUID, vaultCell)

        // Stored as bytes and read back: the same ledger, still valid.
        let restored = try JSONDecoder().decode(GroupLedger.self, from: try JSONEncoder().encode(ledger))
        XCTAssertEqual(restored, ledger)
        XCTAssertEqual(verdict(restored), .valid)

        let group = try XCTUnwrap(try view(ledger).group(definition.anchor))
        XCTAssertEqual(group.cells?.groupCellUUID, groupCell)
        XCTAssertEqual(group.cells?.vaultCellUUID, vaultCell)
        XCTAssertTrue(group.isActive)
        XCTAssertFalse(group.isAbandoned)
        XCTAssertNil(group.stop)
        XCTAssertNil(group.declaration, "a group from a file has no definition in the ledger")
    }

    /// The pure verifier and a real identity vault agree on the signature.
    func testAVaultIdentitySignsTheHead() async throws {
        let owner = try await identity("node:owner")
        let nodeKey = try descriptor(owner)
        let emptySignature = try await owner.sign(data: try GroupLedger.emptySigningData(nodeKey: nodeKey))
        let empty = try GroupLedger.empty(nodeKey: nodeKey, signature: try XCTUnwrap(emptySignature))
        let definition = try await pinned()
        let prepared = try empty.prepare(
            .stopped(definition.anchor, reason: stopReason), actor: nodeKey, nodeKey: nodeKey, now: t0)
        let signature = try await owner.sign(data: prepared.signingData)
        let ledger = try empty.committing(prepared, signature: try XCTUnwrap(signature))
        XCTAssertEqual(ledger.verdict(nodeKey: nodeKey), .valid)
        XCTAssertEqual(ledger.verdict(nodeKey: node.descriptor), .unknownNodeKey)
    }

    // MARK: Truncation

    func testTruncationIsSeenOnlyAgainstAKnownHead() async throws {
        let definition = try await pinned()
        let older = try founded(definition)
        let full = try append(older, .stopped(definition.anchor, reason: stopReason), at: 3)
        XCTAssertNotNil(try view(full).group(definition.anchor)?.stop)

        // The records cut back while the newest head is kept.
        XCTAssertEqual(verdict(GroupLedger(records: Array(full.records.dropLast()), head: full.head)), .brokenChain)
        XCTAssertEqual(verdict(GroupLedger(records: [], head: full.head)), .brokenChain)
        // All records under an older head.
        XCTAssertEqual(verdict(GroupLedger(records: full.records, head: older.head)), .brokenChain)

        // Cut back to an older head the node did sign. With nothing known
        // from elsewhere this passes, and the stop is gone: the stated limit
        // of the same-node tier.
        XCTAssertEqual(verdict(older), .valid)
        XCTAssertNil(try view(older).group(definition.anchor)?.stop)

        // With the newer head known (pinned in the node anchor store, or
        // published), the cut is refused.
        XCTAssertEqual(verdict(older, knownHeads: [full.head]), .sequenceRegression)
        XCTAssertEqual(older.read(nodeKey: node.descriptor, knownHeads: [full.head]), .invalid(.sequenceRegression))
        XCTAssertEqual(verdict(try GroupLedgerForge.empty(node), knownHeads: [full.head]), .sequenceRegression)
        // The ledger at or past the known head is fine.
        XCTAssertEqual(verdict(full, knownHeads: [full.head]), .valid)
        XCTAssertEqual(verdict(full, knownHeads: [older.head, full.head]), .valid)
        XCTAssertEqual(verdict(full, knownHeads: [try GroupLedgerForge.empty(node).head]), .valid)
    }

    // MARK: Reordering

    func testReorderingBreaksTheChain() async throws {
        let definition = try await pinned()
        var ledger = try founded(definition)
        ledger = try append(ledger, .stopped(definition.anchor, reason: stopReason), at: 3)
        ledger = try append(ledger, .resumed(definition.anchor), at: 4)
        ledger = try append(ledger, .stopped(definition.anchor, reason: "Stopped a second time"), at: 5)

        // The stop that stands is taken out by putting the resume last.
        var swapped = ledger.records
        swapped.swapAt(3, 4)
        XCTAssertEqual(verdict(GroupLedger(records: swapped, head: ledger.head)), .brokenChain)

        // Renumbered and re-chained so that the records agree with each
        // other: the head the node signed no longer ends on them.
        let rechained = try GroupLedgerForge.chained(swapped, signer: mallory, claiming: node.descriptor)
        XCTAssertEqual(verdict(GroupLedger(records: rechained.records, head: ledger.head)), .brokenChain)
        // With a head over them that names the node and is signed by
        // someone else.
        XCTAssertEqual(verdict(rechained), .badSignature)

        // A record from the middle taken out.
        var shorter = ledger.records
        shorter.remove(at: 2)
        XCTAssertEqual(verdict(GroupLedger(records: shorter, head: ledger.head)), .brokenChain)
        // The same record twice.
        XCTAssertEqual(verdict(GroupLedger(records: ledger.records + [ledger.records[4]], head: ledger.head)), .brokenChain)
    }

    // MARK: Forged and altered records

    func testForgedOrAlteredRecordIsRefused() async throws {
        let definition = try await pinned()
        var ledger = try founded(definition)
        ledger = try append(ledger, .stopped(definition.anchor, reason: stopReason), at: 3)
        XCTAssertEqual(verdict(ledger), .valid)

        // The cells record pointed at another cell.
        var records = ledger.records
        records[0] = try GroupLedgerForge.altered(records[0]) { $0["vaultCellUUID"] = "5C0FFA1D-0000-4000-8000-0000000000FF" }
        XCTAssertEqual(verdict(GroupLedger(records: records, head: ledger.head)), .brokenChain)

        // The last record altered: nothing after it points at it, the head does.
        records = ledger.records
        records[2] = try GroupLedgerForge.altered(records[2]) { $0["reason"] = "Nothing to see here" }
        XCTAssertEqual(verdict(GroupLedger(records: records, head: ledger.head)), .brokenChain)

        // A resume written by whoever holds the storage, chained correctly.
        let forged = GroupLedgerRecord(
            sequence: 4, previousRecordHash: ledger.head.headHash, anchor: definition.anchor, kind: .resumed,
            actor: node.descriptor, createdAt: "2026-12-02T12:00:04Z")
        let extended = ledger.records + [forged]
        // Under the old head.
        XCTAssertEqual(verdict(GroupLedger(records: extended, head: ledger.head)), .brokenChain)
        // Under a new head that names the node, signed with another key.
        let forgedHead = try GroupLedgerForge.head(
            sequence: 4, headHash: try forged.recordHash(), signer: mallory, claiming: node.descriptor)
        XCTAssertEqual(verdict(GroupLedger(records: extended, head: forgedHead)), .badSignature)
        // Under a new head that honestly names the other key.
        let theirHead = try GroupLedgerForge.head(sequence: 4, headHash: try forged.recordHash(), signer: mallory)
        XCTAssertTrue(theirHead.signatureIsValid())
        XCTAssertEqual(verdict(GroupLedger(records: extended, head: theirHead)), .unknownNodeKey)
        // The node itself appending the same record is accepted.
        XCTAssertEqual(verdict(try append(ledger, .resumed(definition.anchor), at: 4)), .valid)

        // A head with its signature or its number changed.
        var signature = ledger.head.signature
        signature[0] ^= 0x01
        XCTAssertEqual(verdict(GroupLedger(records: ledger.records, head: GroupLedgerHead(
            sequence: 3, headHash: ledger.head.headHash, nodeKey: node.descriptor, signature: signature))), .badSignature)
        XCTAssertEqual(verdict(GroupLedger(records: extended, head: GroupLedgerHead(
            sequence: 4, headHash: try forged.recordHash(), nodeKey: node.descriptor,
            signature: ledger.head.signature))), .badSignature)
        XCTAssertEqual(verdict(GroupLedger(records: ledger.records, head: GroupLedgerHead(
            sequence: 3, headHash: ledger.head.headHash, nodeKey: node.descriptor, signature: Data()))), .badSignature)
    }

    func testAKnownHeadMustBeOnThisChainAndTheNodes() async throws {
        let definition = try await pinned()
        let ledger = try founded(definition)
        // Another history of the same length, signed by the node: what a
        // restored backup of an earlier life of the node looks like.
        var other = try GroupLedgerForge.empty(node)
        other = try append(other, .stopped(definition.anchor, reason: stopReason), at: 1)
        other = try append(other, .resumed(definition.anchor), at: 2)
        XCTAssertEqual(verdict(other), .valid)
        XCTAssertEqual(verdict(other, knownHeads: [ledger.head]), .brokenChain)

        // A known head is never skipped because it is not usable.
        let theirs = try GroupLedgerForge.head(sequence: 0, headHash: GroupLedger.originHash, signer: mallory)
        XCTAssertEqual(verdict(ledger, knownHeads: [theirs]), .unknownNodeKey)
        let forged = try GroupLedgerForge.head(
            sequence: 0, headHash: GroupLedger.originHash, signer: mallory, claiming: node.descriptor)
        XCTAssertEqual(verdict(ledger, knownHeads: [forged]), .badSignature)
        XCTAssertEqual(verdict(ledger, knownHeads: [ledger.head, forged]), .badSignature)
    }

    // MARK: Records this build does not take

    /// The chain and the signature hold (the node signed it), and a record
    /// has a field its kind does not have or lacks one it must have.
    func testRecordShapeIsCheckedEvenUnderTheNodesSignature() async throws {
        let definition = try await pinned()
        let declared = try await ledgerDefinition()
        var ledger = try founded(definition)
        ledger = try append(ledger, .stopped(definition.anchor, reason: stopReason), at: 3)
        ledger = try append(ledger, .declared(declared), at: 4)
        ledger = try append(ledger, .genesisOpened(for: declared), at: 5)
        XCTAssertEqual(verdict(try GroupLedgerForge.chained(ledger.records, signer: node)), .valid,
                       "re-chaining honest records gives a valid ledger")

        let otherBytes = try await ledgerDefinition(slug: "third-group", displayName: "Third group").canonicalFileData()
        let changes: [(String, Int, (inout [String: Any]) -> Void)] = [
            ("cells without a vault cell", 0, { $0["vaultCellUUID"] = nil }),
            ("cells with one UUID twice", 0, { $0["vaultCellUUID"] = $0["groupCellUUID"] }),
            ("cells with one UUID twice in another case", 0, { $0["vaultCellUUID"] = ($0["groupCellUUID"] as! String).lowercased() }),
            ("a cell UUID with a path in it", 0, { $0["groupCellUUID"] = "../other" }),
            ("cells without the definition hash", 0, { $0["definitionHash"] = nil }),
            ("cells with a short seal hash", 0, { $0["sealHash"] = Data(repeating: 1, count: 31).base64EncodedString() }),
            ("cells with a reason", 0, { $0["reason"] = "Why not add one" }),
            ("cells with an expiry", 0, { $0["expiresAt"] = "2026-12-03T12:00:00Z" }),
            ("active with cell UUIDs", 1, { $0["groupCellUUID"] = "A"; $0["vaultCellUUID"] = "B" }),
            ("a stop without a reason", 2, { $0["reason"] = nil }),
            ("a stop with a short reason", 2, { $0["reason"] = "because" }),
            ("a stop with a reason that is not trimmed", 2, { $0["reason"] = " Key rotation under way" }),
            ("a stop with a control character", 2, { $0["reason"] = "Key rotation\u{0007} under way" }),
            ("a stop with hashes", 2, { $0["definitionHash"] = Data(repeating: 1, count: 32).base64EncodedString()
                                        $0["sealHash"] = Data(repeating: 2, count: 32).base64EncodedString() }),
            ("a time that is not one", 2, { $0["createdAt"] = "yesterday" }),
            ("an actor without a key", 2, { var actor = $0["actor"] as! [String: Any]; actor["publicKey"] = ""; $0["actor"] = actor }),
            ("declared without its definition", 3, { $0["definition"] = nil }),
            ("declared with an empty definition", 3, { $0["definition"] = "" }),
            ("declared with another definition hash", 3, { $0["definitionHash"] = Data(repeating: 7, count: 32).base64EncodedString() }),
            ("declared with another seal hash", 3, { $0["sealHash"] = Data(repeating: 7, count: 32).base64EncodedString() }),
            ("declared with an expiry", 3, { $0["expiresAt"] = "2026-12-02T12:05:00Z" }),
            ("a window without an end", 4, { $0["expiresAt"] = nil }),
            ("a window longer than 24 hours", 4, { $0["expiresAt"] = "2026-12-03T12:00:06Z" }),
            ("a window that ends before it opens", 4, { $0["expiresAt"] = "2026-12-02T12:00:05Z" }),
            ("a window with a definition", 4, { $0["definition"] = otherBytes.base64EncodedString() }),
        ]
        for (what, index, change) in changes {
            var records = ledger.records
            records[index] = try GroupLedgerForge.altered(records[index], change)
            let forged = try GroupLedgerForge.chained(records, signer: node)
            XCTAssertTrue(forged.head.signatureIsValid(), what)
            XCTAssertEqual(verdict(forged), .malformedRecord, what)
            XCTAssertEqual(forged.read(nodeKey: node.descriptor), .invalid(.malformedRecord), what)
        }

        // Definition bytes that are not the record's definition (another
        // group's, or not canonical) do not make the ledger malformed: the
        // chain binds the bytes, and whether a build accepts them is that
        // group's matter. The group is unreadable and nothing else changes.
        let notTheRecords: [(String, (inout [String: Any]) -> Void)] = [
            ("declared with another group's definition", { $0["definition"] = otherBytes.base64EncodedString() }),
            ("declared with a definition that is not canonical", {
                let bytes = Data(base64Encoded: $0["definition"] as! String)!
                $0["definition"] = (Data(" ".utf8) + bytes).base64EncodedString() }),
        ]
        for (what, change) in notTheRecords {
            var records = ledger.records
            records[3] = try GroupLedgerForge.altered(records[3], change)
            let forged = try GroupLedgerForge.chained(records, signer: node)
            XCTAssertEqual(verdict(forged), .valid, what)
            let read = try view(forged)
            XCTAssertEqual(read.group(declared.anchor)?.isUnreadable, true, what)
            XCTAssertNil(read.group(declared.anchor)?.declaration?.definition, what)
            XCTAssertThrowsError(try forged.records[3].recordedDefinition(), what)
            XCTAssertEqual(GroupStartPlan(definition: declared, ledger: .verified(read), now: t0.addingTimeInterval(6)).step,
                           .refuse(.definitionConflict), what)
            XCTAssertEqual(read.group(definition.anchor)?.cells?.groupCellUUID, groupCell, what)
        }

        // The longest window and the longest reservation are taken.
        var records = ledger.records
        records[4] = try GroupLedgerForge.altered(records[4]) { $0["expiresAt"] = "2026-12-03T12:00:05Z" }
        XCTAssertEqual(verdict(try GroupLedgerForge.chained(records, signer: node)), .valid)

        // A kind this build does not know does not decode at all: the ledger
        // is then unreadable, which a host reports as unavailable.
        let unknown = try JSONSerialization.data(withJSONObject: {
            var object = try JSONSerialization.jsonObject(with: try JSONEncoder().encode(ledger.records[1])) as! [String: Any]
            object["kind"] = "merged"
            return object
        }())
        XCTAssertThrowsError(try JSONDecoder().decode(GroupLedgerRecord.self, from: unknown))
    }

    /// A reservation written by the node with the wrong length is refused.
    func testReservationLengthIsBounded() async throws {
        let reserved = try await ledgerDefinition()
        let ledger = try append(try GroupLedgerForge.empty(node), .reserved(reserved))
        XCTAssertEqual(ledger.records[0].expiresAt, "2026-12-02T12:10:00Z")
        XCTAssertEqual(ledger.records[0].definition, try reserved.canonicalFileData())
        XCTAssertEqual(try ledger.records[0].recordedDefinition(), reserved)
        for (expiresAt, expected) in [
            ("2026-12-02T12:10:00Z", GroupLedgerVerdict.valid),
            ("2026-12-02T12:10:01Z", .malformedRecord),
            ("2026-12-02T12:00:00Z", .malformedRecord),
        ] {
            let record = try GroupLedgerForge.altered(ledger.records[0]) { $0["expiresAt"] = expiresAt }
            XCTAssertEqual(verdict(try GroupLedgerForge.chained([record], signer: node)), expected, expiresAt)
        }
        let unbounded = try GroupLedgerForge.altered(ledger.records[0]) { $0["expiresAt"] = nil }
        XCTAssertEqual(verdict(try GroupLedgerForge.chained([unbounded], signer: node)), .malformedRecord)
    }

    /// Which record may follow which. The same rules refuse an append and
    /// make a ledger that holds such a step `malformed_record`.
    func testStepsThatMayNotFollowAreRefused() async throws {
        let definition = try await pinned()
        let empty = try GroupLedgerForge.empty(node)
        let ledger = try founded(definition)
        let other = "5C0FFA1D-0000-4000-8000-000000000003"
        let fourth = "5C0FFA1D-0000-4000-8000-000000000004"

        // Cells are recorded once, and no window opens after them.
        assertRefused(.cellsAlreadyRecorded, ledger, .cells(of: definition, groupCellUUID: other, vaultCellUUID: fourth), at: 3)
        assertRefused(.cellsAlreadyRecorded, ledger, .genesisOpened(for: definition), at: 3)
        assertRefused(.alreadyActive, ledger, .active(definition), at: 3)
        assertRefused(.alreadyActive, ledger, .abandoned(definition.anchor), at: 3)
        assertRefused(.cellsNotRecorded, empty, .active(definition))
        assertRefused(.nothingToAbandon, empty, .abandoned(definition.anchor))
        assertRefused(.notReserved, empty, .released(definition.anchor))
        assertRefused(.notStopped, ledger, .resumed(definition.anchor), at: 3)
        let stopped = try append(ledger, .stopped(definition.anchor, reason: stopReason), at: 3)
        assertRefused(.alreadyStopped, stopped, .stopped(definition.anchor, reason: stopReason), at: 4)
        assertRefused(.malformedRecord, ledger, .stopped(definition.anchor, reason: "short"), at: 3)
        assertRefused(.malformedRecord, empty, .cells(of: definition, groupCellUUID: groupCell, vaultCellUUID: groupCell))
        assertRefused(.malformedRecord, empty, .cells(of: definition, groupCellUUID: "", vaultCellUUID: vaultCell))

        // A file definition is not put in the ledger as a declaration.
        assertRefused(.definitionNotForLedger, empty, .declared(definition))
        assertRefused(.definitionNotForLedger, empty, .reserved(definition))

        // A cell belongs to one group.
        let second = try await ledgerDefinition()
        var two = try append(ledger, .declared(second), at: 3)
        assertRefused(.genesisClosed, two, .cells(of: second, groupCellUUID: other, vaultCellUUID: fourth), at: 4)
        two = try append(two, .genesisOpened(for: second), at: 4)
        assertRefused(.cellUUIDTaken, two, .cells(of: second, groupCellUUID: other, vaultCellUUID: vaultCell), at: 5)
        assertRefused(.cellUUIDTaken, two, .cells(of: second, groupCellUUID: groupCell.lowercased(), vaultCellUUID: fourth), at: 5)
        // After the window has closed, to the second.
        assertRefused(.genesisClosed, two, .cells(of: second, groupCellUUID: other, vaultCellUUID: fourth), at: 4 + 86_400)
        // For another definition under the same anchor.
        let changed = try GroupDefinition(validating: {
            var draft = second.draft
            draft.credentialType = "ChangedRoleCredential"
            return draft
        }())
        assertRefused(.definitionHashDiffers, two, .cells(of: changed, groupCellUUID: other, vaultCellUUID: fourth), at: 5)
        assertRefused(.definitionHashDiffers, two, .genesisOpened(for: changed), at: 5)
        assertRefused(.alreadyDeclared, two, .declared(second), at: 5)
        assertRefused(.alreadyDeclared, two, .reserved(changed), at: 5)
        assertRefused(.notReserved, two, .released(second.anchor), at: 5)
        two = try append(two, .cells(of: second, groupCellUUID: other, vaultCellUUID: fourth), at: 4 + 86_399)
        assertRefused(.definitionHashDiffers, two, .active(changed), at: 4 + 86_400)
        two = try append(two, .active(second), at: 4 + 86_400)
        XCTAssertEqual(verdict(two), .valid)
        // An anchor whose cells came from a file is not declared over.
        assertRefused(.alreadyDeclared, ledger, .declared(try definition.with(trust: .nodeLedger)), at: 3)

        // The same steps, written by the node in spite of the rules.
        let active = try GroupLedgerForge.altered(ledger.records[1]) { _ in }
        XCTAssertEqual(verdict(try GroupLedgerForge.chained([active], signer: node)), .malformedRecord,
                       "active with no cells")
        XCTAssertEqual(verdict(try GroupLedgerForge.chained([ledger.records[0], ledger.records[0]], signer: node)),
                       .malformedRecord, "cells twice")
        let resumed = GroupLedgerRecord(
            sequence: 1, previousRecordHash: GroupLedger.originHash, anchor: definition.anchor, kind: .resumed,
            actor: node.descriptor, createdAt: "2026-12-02T12:00:00Z")
        XCTAssertEqual(verdict(try GroupLedgerForge.chained([resumed], signer: node)), .malformedRecord,
                       "a resume with no stop")
    }

    func testDeclarationsMayNotShareNamesOrKeysAndAnAbandonedAnchorStaysTaken() async throws {
        let first = try await ledgerDefinition()
        let creator = try descriptor(try await identity("founder:another-group"))
        var ledger = try append(try GroupLedgerForge.empty(node), .reserved(first), actor: creator)
        XCTAssertEqual(ledger.records[0].actor, creator)
        XCTAssertEqual(try view(ledger).group(first.anchor)?.declaration?.actor, creator)
        XCTAssertEqual(try view(ledger).group(first.anchor)?.holdsNames, true)

        let third = try await ledgerDefinition(slug: "third-group", displayName: "Third group")
        func variant(_ change: (inout GroupDefinition.Draft) throws -> Void) throws -> GroupDefinition {
            var draft = third.draft
            try change(&draft)
            return try GroupDefinition(validating: draft)
        }
        let conflicts: [(GroupLedgerRefusal, GroupDefinition)] = [
            (.duplicateCellName, try variant { $0.names = try GroupNames(validatingGroup: "GROUP-another-group", vault: "ThirdVault") }),
            (.duplicateGroupKey, try variant { $0.custodianKey = first.custodianKey }),
            (.duplicateGroupKey, try variant { $0.cellOwnerKey = first.custodianKey }),
            (.founderIsGroupIdentity, try variant { $0.founders = [first.cellOwnerKey] }),
            (.founderIsGroupIdentity, try variant { $0.cellOwnerKey = first.founders[0] }),
            (.displayNameTaken, try variant { $0.displayName = "ANOTHER  group" }),
        ]
        for (refusal, definition) in conflicts {
            assertRefused(refusal, ledger, .declared(definition), at: 1)
            assertRefused(refusal, ledger, .reserved(definition), at: 1)
            XCTAssertNotNil(first.conflict(with: definition), "the ledger and the definitions agree on what conflicts")
        }
        // Two groups may share a founder.
        let sharedFounder = try variant { $0.founders = first.founders }
        XCTAssertEqual(verdict(try append(ledger, .declared(sharedFounder), at: 1)), .valid)

        // A reservation is founded by its creator in time, not through a window.
        assertRefused(.alreadyDeclared, ledger, .genesisOpened(for: first), at: 1)
        assertRefused(.reservationExpired, ledger,
                      .cells(of: first, groupCellUUID: groupCell, vaultCellUUID: vaultCell), at: 600)

        // Released: the anchor, the names and the keys are free again.
        let released = try append(ledger, .released(first.anchor), at: 2)
        XCTAssertEqual(try view(released).group(first.anchor)?.holdsNames, false)
        for (_, definition) in conflicts {
            XCTAssertEqual(verdict(try append(released, .declared(definition), at: 3)), .valid)
        }
        XCTAssertEqual(verdict(try append(released, .reserved(first), at: 3)), .valid)
        assertRefused(.notReserved, released, .released(first.anchor), at: 3)

        // Abandoned with cells: the anchor, the names, the keys and the two
        // cells are never used again.
        ledger = try append(ledger, .cells(of: first, groupCellUUID: groupCell, vaultCellUUID: vaultCell), at: 599)
        ledger = try append(ledger, .abandoned(first.anchor), at: 700)
        XCTAssertEqual(try view(ledger).group(first.anchor)?.isAbandoned, true)
        XCTAssertEqual(try view(ledger).group(first.anchor)?.isActive, false)
        for entry in [GroupLedgerEntry.declared(first), .reserved(first), .active(first), .released(first.anchor),
                      .genesisOpened(for: first), .abandoned(first.anchor), .resumed(first.anchor),
                      .stopped(first.anchor, reason: stopReason)] {
            assertRefused(.anchorAbandoned, ledger, entry, at: 701)
        }
        for (refusal, definition) in conflicts {
            assertRefused(refusal, ledger, .declared(definition), at: 701)
        }
        ledger = try append(ledger, .declared(third), at: 701)
        ledger = try append(ledger, .genesisOpened(for: third), at: 702)
        assertRefused(.cellUUIDTaken, ledger,
                      .cells(of: third, groupCellUUID: groupCell, vaultCellUUID: "5C0FFA1D-0000-4000-8000-000000000009"), at: 703)
        XCTAssertEqual(try view(ledger).anchors, [first.anchor, third.anchor])
    }

    func testALedgerThatDoesNotVerifyIsNotExtended() async throws {
        let definition = try await pinned()
        let ledger = try founded(definition)
        let stop = GroupLedgerEntry.stopped(definition.anchor, reason: stopReason)

        var records = ledger.records
        records[0] = try GroupLedgerForge.altered(records[0]) { $0["vaultCellUUID"] = "5C0FFA1D-0000-4000-8000-0000000000FF" }
        let tampered = GroupLedger(records: records, head: ledger.head)
        XCTAssertThrowsError(try tampered.prepare(stop, actor: node.descriptor, nodeKey: node.descriptor, now: t0.addingTimeInterval(3))) {
            XCTAssertEqual($0 as? GroupLedgerError, .notValid(.brokenChain))
        }
        XCTAssertThrowsError(try ledger.prepare(stop, actor: node.descriptor, nodeKey: mallory.descriptor, now: t0.addingTimeInterval(3))) {
            XCTAssertEqual($0 as? GroupLedgerError, .notValid(.unknownNodeKey))
        }
        let newer = try append(ledger, stop, at: 3)
        XCTAssertThrowsError(try ledger.prepare(
            stop, actor: node.descriptor, nodeKey: node.descriptor, knownHeads: [newer.head], now: t0.addingTimeInterval(3))
        ) { XCTAssertEqual($0 as? GroupLedgerError, .notValid(.sequenceRegression)) }

        // The new head is taken only under the node key's signature.
        let prepared = try ledger.prepare(stop, actor: node.descriptor, nodeKey: node.descriptor, now: t0.addingTimeInterval(3))
        XCTAssertThrowsError(try ledger.committing(prepared, signature: mallory.sign(prepared.signingData))) {
            XCTAssertEqual($0 as? GroupLedgerError, .signatureRefused)
        }
        XCTAssertThrowsError(try ledger.committing(prepared, signature: Data())) {
            XCTAssertEqual($0 as? GroupLedgerError, .signatureRefused)
        }
        // A record prepared for one head is not put on another.
        XCTAssertThrowsError(try newer.committing(prepared, signature: node.sign(prepared.signingData))) {
            XCTAssertEqual($0 as? GroupLedgerError, .headMoved)
        }
        XCTAssertEqual(verdict(try ledger.committing(prepared, signature: node.sign(prepared.signingData))), .valid)
    }

    // MARK: Start

    func testLedgerUnavailableIsNotEmpty() async throws {
        let definition = try await pinned()
        XCTAssertTrue(definition.genesisIsOpen(now: t0), "the file's own window is open")
        let empty = try GroupLedgerForge.empty(node)

        // What a fresh node with an empty, verified ledger does.
        let onEmpty = GroupStartPlan(definition: definition, ledger: empty.read(nodeKey: node.descriptor), now: t0)
        XCTAssertEqual(onEmpty.step, .genesis)

        // Storage that does not answer is not that.
        let unavailable = GroupLedgerReading(.unavailable, nodeKey: node.descriptor)
        XCTAssertEqual(unavailable, .unavailable)
        XCTAssertEqual(unavailable.refusal, .ledgerUnavailable)
        XCTAssertEqual(GroupStartPlan(definition: definition, ledger: unavailable, now: t0).step, .refuse(.ledgerUnavailable))

        // Storage that answers "nothing here" is not that either: the host
        // makes an empty ledger on purpose, or the group is refused.
        let absent = GroupLedgerReading(.none, nodeKey: node.descriptor)
        XCTAssertEqual(absent, .absent)
        XCTAssertEqual(GroupStartPlan(definition: definition, ledger: absent, now: t0).step, .refuse(.ledgerUnavailable))

        // Nothing stored while a head is known: the ledger was taken away.
        let grown = try founded(definition)
        let removed = GroupLedgerReading(.none, nodeKey: node.descriptor, knownHeads: [grown.head])
        XCTAssertEqual(removed, .invalid(.sequenceRegression))
        XCTAssertEqual(GroupStartPlan(definition: definition, ledger: removed, now: t0).step, .refuse(.ledgerInvalid))
        // The same when an empty one was put in its place.
        let replaced = GroupLedgerReading(.found(empty), nodeKey: node.descriptor, knownHeads: [grown.head])
        XCTAssertEqual(replaced, .invalid(.sequenceRegression))
        XCTAssertEqual(GroupStartPlan(definition: definition, ledger: replaced, now: t0).step, .refuse(.ledgerInvalid))

        // A ledger that does not verify refuses a file group too; it is not
        // founded again.
        let forged = GroupLedgerReading(
            .found(GroupLedger(records: [], head: grown.head)), nodeKey: node.descriptor)
        XCTAssertEqual(forged, .invalid(.brokenChain))
        XCTAssertEqual(GroupStartPlan(definition: definition, ledger: forged, now: t0).step, .refuse(.ledgerInvalid))
        let otherKey = GroupLedgerReading(.found(try GroupLedgerForge.empty(mallory)), nodeKey: node.descriptor)
        XCTAssertEqual(GroupStartPlan(definition: definition, ledger: otherKey, now: t0).step, .refuse(.ledgerInvalid))

        // And a ledger group answers the same codes.
        let declared = try await ledgerDefinition()
        for (reading, refusal) in [(unavailable, GroupEntityRefusal.ledgerUnavailable), (absent, .ledgerUnavailable),
                                   (removed, .ledgerInvalid), (forged, .ledgerInvalid)] {
            let plan = GroupStartPlan(definition: declared, ledger: reading, now: t0)
            XCTAssertEqual(plan.step, .refuse(refusal))
            XCTAssertEqual(plan.refusal(groupCell: .present, vaultCell: .present), refusal)
        }
    }

    func testRecordedCellWhoseFileIsGoneRefusesStorageMissingEvenWithAnOpenGenesisWindow() async throws {
        let definition = try await pinned()
        // Both windows are open: the file's own, and one the node owner
        // opened in the ledger.
        XCTAssertTrue(definition.genesisIsOpen(now: t0.addingTimeInterval(10)))
        var ledger = try append(try GroupLedgerForge.empty(node), .genesisOpened(for: definition))
        let before = GroupStartPlan(definition: definition, ledger: ledger.read(nodeKey: node.descriptor), now: t0.addingTimeInterval(10))
        XCTAssertEqual(before.step, .genesis)

        ledger = try append(ledger, .cells(of: definition, groupCellUUID: groupCell, vaultCellUUID: vaultCell), at: 1)
        let group = try XCTUnwrap(try view(ledger).group(definition.anchor))
        XCTAssertEqual(group.genesisWindow?.isOpen(now: t0.addingTimeInterval(10)), true, "the ledger window is still open")

        let plan = GroupStartPlan(definition: definition, ledger: ledger.read(nodeKey: node.descriptor), now: t0.addingTimeInterval(10))
        XCTAssertEqual(plan.step, .restore(groupCellUUID: groupCell, vaultCellUUID: vaultCell))
        XCTAssertNotEqual(plan.step, .genesis)

        XCTAssertEqual(plan.refusal(groupCell: .missing, vaultCell: .present), .storageMissing)
        XCTAssertEqual(plan.refusal(groupCell: .present, vaultCell: .missing), .storageMissing)
        XCTAssertEqual(plan.refusal(groupCell: .missing, vaultCell: .missing), .storageMissing)
        XCTAssertEqual(plan.refusal(groupCell: .missing, vaultCell: .unavailable), .storageMissing)
        XCTAssertEqual(plan.refusal(groupCell: .unavailable, vaultCell: .present), .cellStorageUnavailable)
        XCTAssertEqual(plan.refusal(groupCell: .present, vaultCell: .unavailable), .cellStorageUnavailable)
        XCTAssertNil(plan.refusal(groupCell: .present, vaultCell: .present))

        // The same once the group is active, and after every window closed.
        ledger = try append(ledger, .active(definition), at: 2)
        for now in [t0.addingTimeInterval(10), FixtureGroup.afterGenesis] {
            let later = GroupStartPlan(definition: definition, ledger: ledger.read(nodeKey: node.descriptor), now: now)
            XCTAssertEqual(later.step, .restore(groupCellUUID: groupCell, vaultCellUUID: vaultCell))
            XCTAssertEqual(later.refusal(groupCell: .present, vaultCell: .missing), .storageMissing)
        }
    }

    func testStartPlanFollowsTheLedger() async throws {
        let definition = try await pinned()
        let empty = try GroupLedgerForge.empty(node)
        func plan(_ definition: GroupDefinition, _ ledger: GroupLedger, at now: Date) -> GroupStartPlan {
            GroupStartPlan(definition: definition, ledger: ledger.read(nodeKey: node.descriptor), now: now)
        }

        // A file group: its own window, or one in the ledger.
        XCTAssertEqual(plan(definition, empty, at: t0).step, .genesis)
        XCTAssertEqual(plan(definition, empty, at: FixtureGroup.afterGenesis).step, .notFounded)
        XCTAssertNil(plan(definition, empty, at: FixtureGroup.afterGenesis).refusal(groupCell: .missing, vaultCell: .missing))
        let after = FixtureGroup.afterGenesis
        let reopened = try GroupLedgerForge.appending(empty, .genesisOpened(for: definition), node: node, now: after)
        XCTAssertEqual(plan(definition, reopened, at: after.addingTimeInterval(86_399)).step, .genesis)
        XCTAssertEqual(plan(definition, reopened, at: after.addingTimeInterval(86_400)).step, .notFounded)

        // A window opened for one definition does not open another under
        // the same anchor, and cells recorded for one do not serve another.
        let changed = try GroupDefinition(validating: {
            var draft = definition.draft
            draft.credentialType = "ChangedRoleCredential"
            draft.trust = .pinned(genesisOpenUntil: nil)
            return draft
        }())
        XCTAssertEqual(plan(changed, reopened, at: after.addingTimeInterval(10)).step, .notFounded)
        let cells = try founded(definition)
        XCTAssertEqual(plan(changed, cells, at: t0).step, .refuse(.definitionConflict))
        // What the hash leaves out may change: roles, sentences, the window.
        let reworded = try GroupDefinition(validating: {
            var draft = definition.draft
            draft.initialRoles = .open
            draft.trust = .pinned(genesisOpenUntil: nil)
            return draft
        }())
        XCTAssertEqual(plan(reworded, cells, at: t0).step, .restore(groupCellUUID: groupCell, vaultCellUUID: vaultCell))

        // A stop in the ledger starts the group stopped, and a resume lifts it.
        let stopped = try append(cells, .stopped(definition.anchor, reason: stopReason), at: 3)
        let stoppedPlan = plan(definition, stopped, at: t0)
        XCTAssertEqual(stoppedPlan.step, .restore(groupCellUUID: groupCell, vaultCellUUID: vaultCell))
        XCTAssertEqual(stoppedPlan.stop?.reason, stopReason)
        XCTAssertEqual(stoppedPlan.stop?.at, "2026-12-02T12:00:03Z")
        XCTAssertEqual(stoppedPlan.stop?.sequence, 3)
        XCTAssertNil(plan(definition, cells, at: t0).stop)
        XCTAssertNil(plan(definition, try append(stopped, .resumed(definition.anchor), at: 4), at: t0).stop)
        // A stop before the group exists is kept too.
        let early = try append(empty, .stopped(definition.anchor, reason: stopReason))
        XCTAssertEqual(plan(definition, early, at: t0).step, .genesis)
        XCTAssertEqual(plan(definition, early, at: t0).stop?.reason, stopReason)

        // A ledger group: the ledger must hold exactly this definition.
        let declared = try await ledgerDefinition()
        XCTAssertFalse(declared.genesisIsOpen(now: t0))
        XCTAssertEqual(plan(declared, empty, at: t0).step, .refuse(.notRegistered))
        var two = try append(cells, .declared(declared), at: 3)
        XCTAssertEqual(plan(declared, two, at: t0).step, .notFounded)
        let other = try GroupDefinition(validating: {
            var draft = declared.draft
            draft.credentialType = "ChangedRoleCredential"
            return draft
        }())
        XCTAssertEqual(plan(other, two, at: t0).step, .refuse(.definitionConflict))
        two = try append(two, .genesisOpened(for: declared), at: 4)
        XCTAssertEqual(plan(declared, two, at: t0.addingTimeInterval(5)).step, .genesis)
        XCTAssertEqual(plan(declared, two, at: t0.addingTimeInterval(4 + 86_400)).step, .notFounded)
        // The same definition later placed in the start-time files is the
        // same group.
        XCTAssertEqual(plan(try declared.with(trust: .pinned(genesisOpenUntil: nil)), two, at: t0.addingTimeInterval(5)).step, .genesis)
        // The first group is untouched by the second.
        XCTAssertEqual(plan(definition, two, at: t0).step, .restore(groupCellUUID: groupCell, vaultCellUUID: vaultCell))

        // A reservation is never founded by a start; an abandoned group is
        // never served.
        let reserved = try await ledgerDefinition(slug: "third-group", displayName: "Third group")
        var third = try append(two, .reserved(reserved), at: 5)
        XCTAssertEqual(plan(reserved, third, at: t0.addingTimeInterval(6)).step, .notFounded)
        // Not even when a window was opened for the same definition before
        // it was reserved. Declared instead, the window stands.
        let windowed = try append(two, .genesisOpened(for: try reserved.with(trust: .pinned(genesisOpenUntil: nil))), at: 5)
        XCTAssertNotNil(try view(windowed).group(reserved.anchor)?.genesisWindow)
        let reservedAfter = try append(windowed, .reserved(reserved), at: 6)
        XCTAssertNil(try view(reservedAfter).group(reserved.anchor)?.genesisWindow)
        XCTAssertEqual(plan(reserved, reservedAfter, at: t0.addingTimeInterval(7)).step, .notFounded)
        XCTAssertEqual(plan(reserved, try append(windowed, .declared(reserved), at: 6), at: t0.addingTimeInterval(7)).step, .genesis)
        third = try append(third, .cells(of: reserved, groupCellUUID: "5C0FFA1D-0000-4000-8000-000000000005",
                                         vaultCellUUID: "5C0FFA1D-0000-4000-8000-000000000006"), at: 6)
        XCTAssertEqual(plan(reserved, third, at: t0.addingTimeInterval(7)).step,
                       .restore(groupCellUUID: "5C0FFA1D-0000-4000-8000-000000000005",
                                vaultCellUUID: "5C0FFA1D-0000-4000-8000-000000000006"))
        third = try append(third, .abandoned(reserved.anchor), at: 7)
        XCTAssertEqual(plan(reserved, third, at: t0.addingTimeInterval(8)).step, .refuse(.definitionConflict))
        // Released: the ledger no longer holds it.
        let released = try append(try append(two, .reserved(reserved), at: 5), .released(reserved.anchor), at: 6)
        XCTAssertEqual(plan(reserved, released, at: t0.addingTimeInterval(7)).step, .refuse(.notRegistered))
    }

    // MARK: A ledger group needs its record

    func testCellsOfALedgerGroupNeedItsDefinitionInTheLedger() async throws {
        let created = try await ledgerDefinition()
        let creator = try descriptor(try await identity("founder:another-group"))
        let empty = try GroupLedgerForge.empty(node)
        let cells = GroupLedgerEntry.cells(of: created, groupCellUUID: groupCell, vaultCellUUID: vaultCell)

        // A ledger definition the ledger never held: nothing is founded on it.
        assertRefused(.notReserved, empty, cells)
        assertRefused(.notReserved, empty, .genesisOpened(for: created))
        assertRefused(.notReserved, empty, .active(created))

        // The reservation was released (it ran out, or was cancelled) while
        // the creator's confirmation was on its way.
        let reserved = try append(empty, .reserved(created), actor: creator)
        let released = try append(reserved, .released(created.anchor), at: 5)
        assertRefused(.notReserved, released, cells, at: 6)
        assertRefused(.notReserved, released, .genesisOpened(for: created), at: 6)
        assertRefused(.notReserved, released, .active(created), at: 6)
        // The names it let go are someone else's to take, and stay theirs.
        let taken = try append(released, .reserved(try await ledgerDefinition(slug: "third-group", displayName: "Another group")), at: 6)
        assertRefused(.notReserved, taken, cells, at: 7)
        // While reserved, the same record is taken.
        XCTAssertEqual(verdict(try append(reserved, cells, at: 5)), .valid)

        // The same through the one gate a host has: release first, then the
        // confirmation's cells.
        let node = self.node
        let book = try GroupLedgerBook(opening: reserved, nodeKey: node.descriptor, sign: { node.sign($0) }, store: { _, _ in })
        try await book.append(.released(created.anchor), actor: node.descriptor, now: t0.addingTimeInterval(5))
        do {
            try await book.append(cells, actor: creator, now: t0.addingTimeInterval(5))
            XCTFail("cells recorded for a released reservation")
        } catch {
            XCTAssertEqual(error as? GroupLedgerError, .refused(.notReserved))
        }
        guard case .verified(let after) = await book.reading else { return XCTFail("the book's ledger does not verify") }
        XCTAssertNil(after.group(created.anchor)?.cells)

        // A declared group cannot get round its window by being undeclared.
        let declared = try append(empty, .declared(created))
        assertRefused(.genesisClosed, declared, cells, at: 1)
        // A group from a start-time file needs no record of its definition.
        let file = try await pinned()
        XCTAssertEqual(verdict(try append(empty, .cells(of: file, groupCellUUID: groupCell, vaultCellUUID: vaultCell))), .valid)
    }

    // MARK: A definition this build does not accept

    /// A declared record as an older or other build wrote it: the time zone
    /// is one this runtime does not have. The record's hashes are the ones
    /// that build recorded.
    private func writtenByAnotherBuild(_ record: GroupLedgerRecord) throws -> GroupLedgerRecord {
        try GroupLedgerForge.altered(record) {
            var definition = try! JSONSerialization.jsonObject(
                with: Data(base64Encoded: $0["definition"] as! String)!) as! [String: Any]
            definition["timeZoneID"] = "Mars/Olympus_Mons"
            $0["definition"] = try! JSONSerialization.data(withJSONObject: definition, options: [.sortedKeys]).base64EncodedString()
        }
    }

    func testADefinitionThisBuildDoesNotAcceptRefusesOnlyItsOwnGroup() async throws {
        let definition = try await pinned()
        let second = try await ledgerDefinition()
        let third = try await ledgerDefinition(slug: "third-group", displayName: "Third group")
        let fourth = try await ledgerDefinition(slug: "fourth-group", displayName: "Fourth group")
        var ledger = try founded(definition)
        ledger = try append(ledger, .declared(second), at: 3)
        ledger = try append(ledger, .genesisOpened(for: second), at: 4)
        ledger = try append(ledger, .declared(third), at: 5)
        ledger = try append(ledger, .reserved(fourth), at: 6)

        var records = ledger.records
        records[2] = try writtenByAnotherBuild(records[2])
        XCTAssertThrowsError(try GroupDefinition.decodeRecorded(try XCTUnwrap(records[2].definition))) {
            XCTAssertEqual($0 as? GroupDefinitionError, .invalidTimeZone)
        }
        let drifted = try GroupLedgerForge.chained(records, signer: node)

        // The chain and the signature bind the bytes, so the ledger verifies.
        XCTAssertEqual(verdict(drifted), .valid)
        XCTAssertEqual(drifted.read(nodeKey: node.descriptor).refusal, nil)
        let read = try view(drifted)
        // Only that group is refused.
        let unreadable = try XCTUnwrap(read.group(second.anchor))
        XCTAssertTrue(unreadable.isUnreadable)
        XCTAssertTrue(unreadable.holdsNames)
        XCTAssertNil(unreadable.declaration?.definition)
        XCTAssertEqual(unreadable.declaration?.definitionHash, try second.definitionHash(), "the hashes as recorded")
        func plan(_ definition: GroupDefinition) -> GroupStartPlan.Step {
            GroupStartPlan(definition: definition, ledger: .verified(read), now: t0.addingTimeInterval(10)).step
        }
        XCTAssertEqual(plan(second), .refuse(.definitionConflict))
        XCTAssertEqual(plan(try second.with(trust: .pinned(genesisOpenUntil: FixtureGroup.genesisOpenUntil))), .refuse(.definitionConflict))
        XCTAssertEqual(plan(definition), .restore(groupCellUUID: groupCell, vaultCellUUID: vaultCell))
        XCTAssertEqual(plan(third), .notFounded)
        XCTAssertEqual(read.group(third.anchor)?.isUnreadable, false)
        XCTAssertEqual(read.group(third.anchor)?.declaration?.definition, third)

        // The ledger can still be written: the other groups, and a stop or
        // an abandonment of the unreadable one.
        XCTAssertEqual(verdict(try append(drifted, .stopped(definition.anchor, reason: stopReason), at: 10)), .valid)
        XCTAssertEqual(verdict(try append(drifted, .genesisOpened(for: third), at: 10)), .valid)
        XCTAssertEqual(verdict(try append(drifted, .stopped(second.anchor, reason: stopReason), at: 10)), .valid)
        let other = "5C0FFA1D-0000-4000-8000-000000000003"
        let last = "5C0FFA1D-0000-4000-8000-000000000004"
        XCTAssertEqual(verdict(try append(drifted, .cells(of: fourth, groupCellUUID: other, vaultCellUUID: last), at: 10)), .valid)
        // Nothing is founded on it, although its window is open.
        assertRefused(.definitionUnreadable, drifted, .cells(of: second, groupCellUUID: other, vaultCellUUID: last), at: 10)
        assertRefused(.definitionUnreadable, drifted, .genesisOpened(for: second), at: 10)
        assertRefused(.definitionUnreadable, drifted, .declared(second), at: 10)
        // What names and keys it holds cannot be read, so no new definition
        // is taken while it holds them.
        let fifth = try await ledgerDefinition(slug: "fifth-group", displayName: "Fifth group")
        assertRefused(.definitionUnreadable, drifted, .declared(fifth), at: 10)
        assertRefused(.definitionUnreadable, drifted, .reserved(fifth), at: 10)
        let abandoned = try append(drifted, .abandoned(second.anchor), at: 10)
        assertRefused(.definitionUnreadable, abandoned, .declared(fifth), at: 11)

        // Records written about it before the build changed are read back.
        var withCells = try append(ledger, .cells(of: second, groupCellUUID: other, vaultCellUUID: last), at: 7)
        withCells = try append(withCells, .active(second), at: 8)
        var later = withCells.records
        later[2] = try writtenByAnotherBuild(later[2])
        let laterDrifted = try GroupLedgerForge.chained(later, signer: node)
        XCTAssertEqual(verdict(laterDrifted), .valid)
        XCTAssertEqual(try view(laterDrifted).group(second.anchor)?.cells?.groupCellUUID, other)
        XCTAssertEqual(GroupStartPlan(definition: second, ledger: laterDrifted.read(nodeKey: node.descriptor), now: t0).step,
                       .refuse(.definitionConflict))

        // An unreadable reservation that is released holds nothing any more.
        var reservedRecords = ledger.records
        reservedRecords[5] = try writtenByAnotherBuild(reservedRecords[5])
        let reservedDrifted = try GroupLedgerForge.chained(reservedRecords, signer: node)
        XCTAssertEqual(try view(reservedDrifted).group(fourth.anchor)?.isUnreadable, true)
        assertRefused(.definitionUnreadable, reservedDrifted, .declared(fifth), at: 10)
        let let_go = try append(reservedDrifted, .released(fourth.anchor), at: 10)
        XCTAssertEqual(verdict(try append(let_go, .declared(fifth), at: 11)), .valid)

        // A new record is still held to everything: the node does not write
        // a definition this build does not accept.
        let prepared = try GroupLedgerForge.empty(node).prepare(.declared(second), actor: node.descriptor, nodeKey: node.descriptor, now: t0)
        var bad = GroupLedgerReplay()
        XCTAssertThrowsError(try bad.apply(try writtenByAnotherBuild(prepared.record), appending: true)) {
            XCTAssertEqual($0 as? GroupLedgerRefusal, .malformedRecord)
        }
    }

    // MARK: Time never moves back

    func testTimeNeverMovesBackAlongTheChain() async throws {
        let definition = try await pinned()
        let declared = try await ledgerDefinition()
        let day: TimeInterval = 86_400
        var ledger = try append(try GroupLedgerForge.empty(node), .declared(declared))
        ledger = try append(ledger, .genesisOpened(for: declared), at: 1)
        // Three days on the window has long closed.
        ledger = try append(ledger, .stopped(definition.anchor, reason: stopReason), at: 3 * day)
        let cells = GroupLedgerEntry.cells(of: declared, groupCellUUID: groupCell, vaultCellUUID: vaultCell)
        assertRefused(.genesisClosed, ledger, cells, at: 3 * day + 1)
        // A clock that was set back (or a caller with an old time) does not
        // open it again.
        assertRefused(.timeWentBack, ledger, cells, at: 3_600)
        assertRefused(.timeWentBack, ledger, .resumed(definition.anchor), at: 3 * day - 1)
        // The same second is not earlier.
        XCTAssertEqual(verdict(try append(ledger, .resumed(definition.anchor), at: 3 * day)), .valid)

        // A reservation that ran out stays run out.
        let reserved = try await ledgerDefinition(slug: "third-group", displayName: "Third group")
        var held = try append(try GroupLedgerForge.empty(node), .reserved(reserved))
        held = try append(held, .stopped(definition.anchor, reason: stopReason), at: 601)
        let late = GroupLedgerEntry.cells(of: reserved, groupCellUUID: groupCell, vaultCellUUID: vaultCell)
        assertRefused(.reservationExpired, held, late, at: 601)
        assertRefused(.timeWentBack, held, late, at: 599)

        // Written by the node in spite of the rule: the ledger is refused.
        let honest = try append(ledger, .resumed(definition.anchor), at: 3 * day)
        var records = honest.records
        records[3] = try GroupLedgerForge.altered(records[3]) { $0["createdAt"] = "2026-12-02T13:00:00Z" }
        let backwards = try GroupLedgerForge.chained(records, signer: node)
        XCTAssertTrue(backwards.head.signatureIsValid())
        XCTAssertEqual(verdict(backwards), .malformedRecord)
        XCTAssertEqual(backwards.read(nodeKey: node.descriptor), .invalid(.malformedRecord))

        // The book holds its callers to it too.
        let node = self.node
        let book = try GroupLedgerBook(opening: ledger, nodeKey: node.descriptor, sign: { node.sign($0) }, store: { _, _ in })
        do {
            try await book.append(cells, actor: node.descriptor, now: t0.addingTimeInterval(3_600))
            XCTFail("founded three days after the window closed")
        } catch {
            XCTAssertEqual(error as? GroupLedgerError, .refused(.timeWentBack))
        }
    }

    // MARK: Plan and append agree

    func testStartPlanGivesGenesisOnlyWhereTheLedgerTakesTheCells() async throws {
        let empty = try GroupLedgerForge.empty(node)
        let fileWindow = GroupTrustAnchor.pinned(genesisOpenUntil: FixtureGroup.genesisOpenUntil)
        let day: TimeInterval = 86_400

        /// The plan's step, and what the ledger says to the cells record at
        /// the same time.
        func both(_ definition: GroupDefinition, _ ledger: GroupLedger, at offset: TimeInterval,
                  file: StaticString = #filePath, line: UInt = #line) -> (GroupStartPlan.Step, GroupLedgerError?) {
            let now = t0.addingTimeInterval(offset)
            let step = GroupStartPlan(definition: definition, ledger: ledger.read(nodeKey: node.descriptor), now: now).step
            var refusal: GroupLedgerError?
            do {
                _ = try GroupLedgerForge.appending(
                    ledger, .cells(of: definition, groupCellUUID: groupCell, vaultCellUUID: vaultCell), node: node, now: now)
            } catch {
                refusal = error as? GroupLedgerError ?? .unavailable
            }
            // The ledger cannot see a file's own window, so it may take cells
            // the plan does not ask for; what the plan asks for it takes.
            if step == .genesis {
                XCTAssertNil(refusal, "the plan says genesis and the ledger refuses the cells", file: file, line: line)
            }
            return (step, refusal)
        }

        // Declared at runtime, no window in the ledger; the same definition
        // later placed in the start-time files with a window of its own.
        let declared = try await ledgerDefinition()
        let inFile = try declared.with(trust: fileWindow)
        XCTAssertTrue(inFile.genesisIsOpen(now: t0.addingTimeInterval(10)))
        XCTAssertEqual(try inFile.definitionHash(), try declared.definitionHash())
        var ledger = try append(empty, .declared(declared))
        var result = both(inFile, ledger, at: 10)
        XCTAssertEqual(result.0, .notFounded, "a declared group is founded in a ledger window only")
        XCTAssertEqual(result.1, .refused(.genesisClosed))
        ledger = try append(ledger, .genesisOpened(for: declared), at: 11)
        XCTAssertEqual(both(inFile, ledger, at: 12).0, .genesis)
        XCTAssertEqual(both(declared, ledger, at: 12).0, .genesis)
        // The ledger window has run out; the file's own is still open.
        result = both(inFile, ledger, at: 11 + day)
        XCTAssertEqual(result.0, .notFounded)
        XCTAssertEqual(result.1, .refused(.genesisClosed))

        // A reservation is never founded by a start, whatever a file says.
        let reserved = try await ledgerDefinition(slug: "third-group", displayName: "Third group")
        let held = try append(empty, .reserved(reserved))
        XCTAssertEqual(GroupStartPlan(definition: try reserved.with(trust: fileWindow),
                                      ledger: held.read(nodeKey: node.descriptor), now: t0.addingTimeInterval(10)).step, .notFounded)

        // A file group: a window was opened in the ledger for the file as it
        // was, and the file is then edited with its own window open.
        let v1 = try await pinned()
        let v2 = try GroupDefinition(validating: {
            var draft = v1.draft
            draft.credentialType = "ChangedRoleCredential"
            return draft
        }())
        XCTAssertTrue(v2.genesisIsOpen(now: t0.addingTimeInterval(10)))
        let opened = try append(empty, .genesisOpened(for: v1))
        XCTAssertEqual(both(v1, opened, at: 10).0, .genesis)
        result = both(v2, opened, at: 10)
        XCTAssertEqual(result.0, .notFounded, "a window open in the ledger is for another definition")
        XCTAssertEqual(result.1, .refused(.definitionHashDiffers))
        // Once that window has run out it says nothing, and the file's own
        // window founds the edited group.
        result = both(v2, opened, at: day)
        XCTAssertEqual(result.0, .genesis)
        XCTAssertNil(result.1)
        // After every window: nothing.
        let after = FixtureGroup.afterGenesis.timeIntervalSince(t0)
        XCTAssertEqual(both(v2, opened, at: after).0, .notFounded)
        XCTAssertEqual(both(v1, opened, at: after).0, .notFounded)
    }

    // MARK: A creator's limit

    func testWhatCountsAgainstACreatorsLimit() async throws {
        let created = try await ledgerDefinition()
        let creator = try descriptor(try await identity("founder:another-group"))
        let empty = try GroupLedgerForge.empty(node)
        func group(_ ledger: GroupLedger) throws -> GroupLedgerGroup {
            try XCTUnwrap(try view(ledger).group(created.anchor))
        }
        let at = { (offset: TimeInterval) in self.t0.addingTimeInterval(offset) }

        // An open reservation counts, and is the creator's one open one.
        let reserved = try append(empty, .reserved(created), actor: creator)
        XCTAssertEqual(try group(reserved).creator, creator)
        XCTAssertTrue(try group(reserved).isOpenReservation(now: at(599)))
        XCTAssertTrue(try group(reserved).countsAgainstCreatorLimit(now: at(599)))
        // Run out and not yet released: the names are held, the count is not.
        XCTAssertFalse(try group(reserved).isOpenReservation(now: at(600)))
        XCTAssertFalse(try group(reserved).countsAgainstCreatorLimit(now: at(600)))
        XCTAssertTrue(try group(reserved).holdsNames)

        // With cells, and active: a group of the creator's, whatever the time.
        let cells = try append(reserved, .cells(of: created, groupCellUUID: groupCell, vaultCellUUID: vaultCell), at: 5)
        XCTAssertFalse(try group(cells).isOpenReservation(now: at(6)))
        XCTAssertTrue(try group(cells).countsAgainstCreatorLimit(now: at(86_400)))
        let active = try append(cells, .active(created), at: 6)
        XCTAssertTrue(try group(active).countsAgainstCreatorLimit(now: at(86_400)))

        // A creation that failed and was abandoned keeps its names for good
        // and no longer counts.
        for failed in [try append(cells, .abandoned(created.anchor), at: 6), try append(reserved, .abandoned(created.anchor), at: 6)] {
            XCTAssertTrue(try group(failed).holdsNames)
            XCTAssertFalse(try group(failed).isOpenReservation(now: at(7)))
            XCTAssertFalse(try group(failed).countsAgainstCreatorLimit(now: at(7)))
        }
        // Released: nothing held, nothing counted.
        let released = try append(reserved, .released(created.anchor), at: 6)
        XCTAssertFalse(try group(released).holdsNames)
        XCTAssertFalse(try group(released).countsAgainstCreatorLimit(now: at(7)))
        XCTAssertNil(try group(released).creator)
        // A group the node owner declared, or one from a file, is nobody's.
        var declared = try append(empty, .declared(created))
        declared = try append(declared, .genesisOpened(for: created), at: 1)
        declared = try append(declared, .cells(of: created, groupCellUUID: groupCell, vaultCellUUID: vaultCell), at: 2)
        XCTAssertNil(try group(declared).creator)
        XCTAssertFalse(try group(declared).countsAgainstCreatorLimit(now: at(3)))
    }

    // MARK: Receipt

    func testReceiptVerdicts() async throws {
        let definition = try await pinned()
        let seal = try definition.unsignedSeal()
        let atFounding = try founded(definition)
        let receipt = try XCTUnwrap(try view(atFounding).receipt(for: seal))
        XCTAssertEqual(receipt.record.kind, .active)
        XCTAssertEqual(receipt.head, atFounding.head)
        XCTAssertTrue(receipt.isIssued(by: node.descriptor))
        XCTAssertEqual(try JSONDecoder().decode(GroupFoundingReceipt.self, from: try JSONEncoder().encode(receipt)), receipt)

        // Later, with more records on the ledger.
        let later = try append(atFounding, .stopped(definition.anchor, reason: stopReason), at: 3)
        XCTAssertEqual(try view(atFounding).verdict(on: receipt), .valid)
        XCTAssertEqual(try view(later).verdict(on: receipt), .valid)
        XCTAssertNil(try view(later).receipt(for: seal), "a receipt is issued when the active record is the head")

        // The ledger cut back to before the founding: locally valid, and the
        // founder's receipt shows the cut.
        let cut = GroupLedger(records: [], head: try GroupLedgerForge.empty(node).head)
        XCTAssertEqual(verdict(cut), .valid)
        XCTAssertEqual(try view(cut).verdict(on: receipt), .truncated)
        let cells = try append(try GroupLedgerForge.empty(node), .cells(of: definition, groupCellUUID: groupCell, vaultCellUUID: vaultCell), at: 1)
        XCTAssertEqual(try view(cells).verdict(on: receipt), .truncated)

        // Another history under the node's key holds another record there.
        var other = try append(try GroupLedgerForge.empty(node), .stopped(definition.anchor, reason: stopReason), at: 1)
        other = try append(other, .resumed(definition.anchor), at: 2)
        XCTAssertEqual(try view(other).verdict(on: receipt), .mismatch)

        // Receipts that say nothing about the ledger.
        let otherSeal = try await ledgerDefinition().unsignedSeal()
        let invalid: [(String, GroupFoundingReceipt)] = [
            ("another group's seal", GroupFoundingReceipt(seal: otherSeal, record: receipt.record, head: receipt.head)),
            ("a record that is not the head", GroupFoundingReceipt(seal: seal, record: atFounding.records[0], head: receipt.head)),
            ("a record that is not active", GroupFoundingReceipt(seal: seal, record: cells.records[0], head: cells.head)),
            ("signed by another key", GroupFoundingReceipt(seal: seal, record: receipt.record, head: try GroupLedgerForge.head(
                sequence: 2, headHash: receipt.head.headHash, signer: mallory))),
            ("signed by another key in the node's name", GroupFoundingReceipt(seal: seal, record: receipt.record, head: try GroupLedgerForge.head(
                sequence: 2, headHash: receipt.head.headHash, signer: mallory, claiming: node.descriptor))),
            ("a changed record", GroupFoundingReceipt(
                seal: seal, record: try GroupLedgerForge.altered(receipt.record) { $0["createdAt"] = "2026-12-02T12:00:09Z" },
                head: receipt.head)),
        ]
        for (what, forged) in invalid {
            XCTAssertFalse(forged.isIssued(by: node.descriptor), what)
            XCTAssertEqual(try view(later).verdict(on: forged), .invalid, what)
            XCTAssertEqual(try view(cut).verdict(on: forged), .invalid, what)
        }
        // A seal with another display name is another seal.
        var renamed = seal
        renamed.displayName = "Someone else"
        XCTAssertEqual(try view(later).verdict(on: GroupFoundingReceipt(seal: renamed, record: receipt.record, head: receipt.head)), .invalid)
    }

    // MARK: One writer

    private actor Stored {
        var ledgers: [GroupLedger] = []
        var fail = false
        /// Throws after the write has landed, as a failed read-back does.
        var failAfterWriting = false
        /// The head storage is at, once it is known.
        var head: GroupLedgerHead?
        /// Compare and swap, as `GroupLedgerBook.Store` asks.
        func take(_ ledger: GroupLedger, replacing: GroupLedgerHead) throws {
            if fail { throw CocoaError(.fileWriteUnknown) }
            if let head, head != replacing { throw GroupLedgerError.headMoved }
            ledgers.append(ledger)
            head = ledger.head
            if failAfterWriting { throw CocoaError(.fileReadUnknown) }
        }
        func setFail(_ value: Bool) { fail = value }
        func setFailAfterWriting(_ value: Bool) { failAfterWriting = value }
        func start(at head: GroupLedgerHead) { self.head = head }
    }

    func testConcurrentAppendsNeverShareASequence() async throws {
        let stored = Stored()
        let node = self.node
        let book = try GroupLedgerBook(
            opening: try GroupLedgerForge.empty(node), nodeKey: node.descriptor,
            sign: { data in
                // Give the other appends every chance to run in between.
                for _ in 0..<5 { await Task.yield() }
                return node.sign(data)
            },
            store: { ledger, replacing in
                for _ in 0..<5 { await Task.yield() }
                try await stored.take(ledger, replacing: replacing)
            })
        let count = 24
        let t0 = self.t0
        let sequences = try await withTimeout(seconds: 60, "concurrent appends") {
            try await withThrowingTaskGroup(of: UInt64.self) { group in
                for index in 0..<count {
                    group.addTask {
                        let anchor = try GroupAnchor(slug: "concurrent-\(index)")
                        return try await book.append(
                            .stopped(anchor, reason: "Stopped by task \(index)"), actor: node.descriptor, now: t0).record.sequence
                    }
                }
                var out: [UInt64] = []
                for try await sequence in group { out.append(sequence) }
                return out
            }
        }
        XCTAssertEqual(sequences.sorted(), (1...UInt64(count)).map { $0 }, "every append got its own sequence, and none failed")

        let current = await book.current
        let final = try XCTUnwrap(current)
        XCTAssertEqual(final.records.count, count)
        XCTAssertEqual(verdict(final), .valid)
        XCTAssertEqual(Set(final.records.map(\.anchor)).count, count)
        // Stored once per record, in order, each one a valid ledger.
        let ledgers = await stored.ledgers
        XCTAssertEqual(ledgers.map(\.head.sequence), (1...UInt64(count)).map { $0 })
        XCTAssertEqual(ledgers.last, final)
        for ledger in ledgers {
            XCTAssertEqual(verdict(ledger), .valid)
        }
    }

    func testARecordCountsOnlyAfterItIsStored() async throws {
        let definition = try await pinned()
        let stored = Stored()
        let node = self.node
        let mallory = self.mallory
        let signer = SignerSwitch()
        let book = try GroupLedgerBook(
            opening: try founded(definition), nodeKey: node.descriptor,
            sign: { data in
                switch await signer.mode {
                case .node: return node.sign(data)
                case .other: return mallory.sign(data)
                case .fails: throw GroupLedgerError.unavailable
                }
            },
            store: { try await stored.take($0, replacing: $1) })
        let stop = GroupLedgerEntry.stopped(definition.anchor, reason: stopReason)

        // A vault that will not sign, or signs with another key: nothing is
        // stored and the ledger stays usable.
        for mode in [SignerSwitch.Mode.fails, .other] {
            await signer.set(mode)
            do {
                try await book.append(stop, actor: node.descriptor, now: t0.addingTimeInterval(3))
                XCTFail("appended without the node's signature")
            } catch {
                XCTAssertEqual(error as? GroupLedgerError, .signatureRefused)
            }
        }
        let afterRefusals = await stored.ledgers
        XCTAssertEqual(afterRefusals, [])
        let stillOpen = await book.current
        XCTAssertEqual(stillOpen?.head.sequence, 2)

        // A refused step leaves it usable too.
        await signer.set(.node)
        do {
            try await book.append(.resumed(definition.anchor), actor: node.descriptor, now: t0.addingTimeInterval(3))
            XCTFail("resumed a group that is not stopped")
        } catch {
            XCTAssertEqual(error as? GroupLedgerError, .refused(.notStopped))
        }

        // The write fails: the record does not count here, and since what
        // storage holds is not known, the caller is told exactly that and
        // the ledger is unavailable from here on.
        await stored.setFail(true)
        do {
            try await book.append(stop, actor: node.descriptor, now: t0.addingTimeInterval(3))
            XCTFail("a failed write was reported as stored")
        } catch {
            XCTAssertEqual(error as? GroupLedgerError, .outcomeUnknown)
        }
        let reading = await book.reading
        XCTAssertEqual(reading, .unavailable)
        let current = await book.current
        XCTAssertNil(current)
        XCTAssertEqual(GroupStartPlan(definition: definition, ledger: reading, now: t0.addingTimeInterval(3)).step, .refuse(.ledgerUnavailable))
        await stored.setFail(false)
        do {
            try await book.append(stop, actor: node.descriptor, now: t0.addingTimeInterval(3))
            XCTFail("appended after a failed write")
        } catch {
            XCTAssertEqual(error as? GroupLedgerError, .unavailable)
        }
        let afterFailure = await stored.ledgers
        XCTAssertEqual(afterFailure, [])

        // A book is opened only on a ledger that verifies, and holds the
        // heads it is told are known.
        let good = try founded(definition)
        var records = good.records
        records[0] = try GroupLedgerForge.altered(records[0]) { $0["vaultCellUUID"] = "5C0FFA1D-0000-4000-8000-0000000000FF" }
        XCTAssertThrowsError(try GroupLedgerBook(
            opening: GroupLedger(records: records, head: good.head), nodeKey: node.descriptor,
            sign: { node.sign($0) }, store: { _, _ in })
        ) { XCTAssertEqual($0 as? GroupLedgerError, .notValid(.brokenChain)) }
        let newer = try append(good, stop, at: 3)
        XCTAssertThrowsError(try GroupLedgerBook(
            opening: good, nodeKey: node.descriptor, knownHeads: [newer.head],
            sign: { node.sign($0) }, store: { _, _ in })
        ) { XCTAssertEqual($0 as? GroupLedgerError, .notValid(.sequenceRegression)) }

        // And when the write goes through, the record counts.
        let working = try GroupLedgerBook(
            opening: good, nodeKey: node.descriptor, sign: { node.sign($0) }, store: { try await stored.take($0, replacing: $1) })
        let appended = try await working.append(stop, actor: node.descriptor, now: t0.addingTimeInterval(3))
        XCTAssertEqual(appended.record.sequence, 3)
        let workingLedger = await working.current
        XCTAssertEqual(appended.head, workingLedger?.head)
        let afterAppend = await stored.ledgers
        XCTAssertEqual(afterAppend.count, 1)
        guard case .verified(let view) = await working.reading else {
            return XCTFail("the book's ledger does not verify")
        }
        XCTAssertEqual(view.group(definition.anchor)?.stop?.reason, stopReason)
        XCTAssertEqual(afterAppend.first.map { verdict($0) }, .valid)
    }

    /// Two books on one stored ledger (two hosts, a host built twice, a
    /// second process): the later write does not replace the earlier one.
    func testASecondWriterDoesNotOverwriteARecord() async throws {
        let definition = try await pinned()
        let other = try await ledgerDefinition()
        let start = try founded(definition)
        let stored = Stored()
        await stored.start(at: start.head)
        let node = self.node
        func book() throws -> GroupLedgerBook {
            try GroupLedgerBook(opening: start, nodeKey: node.descriptor, sign: { node.sign($0) },
                                store: { try await stored.take($0, replacing: $1) })
        }
        let first = try book()
        let second = try book()

        try await first.append(.stopped(definition.anchor, reason: stopReason), actor: node.descriptor, now: t0.addingTimeInterval(3))
        do {
            try await second.append(.declared(other), actor: node.descriptor, now: t0.addingTimeInterval(4))
            XCTFail("a second writer replaced the ledger")
        } catch {
            XCTAssertEqual(error as? GroupLedgerError, .headMoved)
        }
        // Storage holds the stop, once.
        let ledgers = await stored.ledgers
        XCTAssertEqual(ledgers.count, 1)
        XCTAssertEqual(try view(try XCTUnwrap(ledgers.last)).group(definition.anchor)?.stop?.reason, stopReason)
        // The second book knows its ledger is not the stored one.
        let stale = await second.reading
        XCTAssertEqual(stale, .unavailable)
        do {
            try await second.append(.declared(other), actor: node.descriptor, now: t0.addingTimeInterval(4))
            XCTFail("appended on a ledger someone else moved")
        } catch {
            XCTAssertEqual(error as? GroupLedgerError, .unavailable)
        }
        // Having read what storage holds, it sees the stop and goes on from it.
        try await second.reopen(on: try XCTUnwrap(ledgers.last))
        guard case .verified(let reopened) = await second.reading else { return XCTFail("not reopened") }
        XCTAssertNotNil(reopened.group(definition.anchor)?.stop)
        let appended = try await second.append(.declared(other), actor: node.descriptor, now: t0.addingTimeInterval(4))
        XCTAssertEqual(appended.record.sequence, 4)
        let all = await stored.ledgers
        let final = try XCTUnwrap(all.last)
        XCTAssertEqual(final.records.map(\.kind), [.cells, .active, .stopped, .declared])
        XCTAssertEqual(verdict(final), .valid)
    }

    /// The write landed and its read-back failed: the caller is not told
    /// the act did not happen, and what happened is read from storage.
    func testAWriteWhoseOutcomeIsNotKnownIsNotReportedAsNotDone() async throws {
        let definition = try await pinned()
        let start = try append(try founded(definition), .stopped(definition.anchor, reason: stopReason), at: 3)
        let stored = Stored()
        await stored.start(at: start.head)
        let node = self.node
        let book = try GroupLedgerBook(opening: start, nodeKey: node.descriptor, sign: { node.sign($0) },
                                       store: { try await stored.take($0, replacing: $1) })
        await stored.setFailAfterWriting(true)
        do {
            try await book.append(.resumed(definition.anchor), actor: node.descriptor, now: t0.addingTimeInterval(4))
            XCTFail("a write that was not read back was reported as stored")
        } catch {
            XCTAssertEqual(error as? GroupLedgerError, .outcomeUnknown)
        }
        let unknown = await book.reading
        XCTAssertEqual(unknown, .unavailable, "neither stopped nor resumed is claimed")
        await stored.setFailAfterWriting(false)

        // A ledger cut back to before the last head the book stored, another
        // history, and one that does not verify are not taken.
        let older = try founded(definition)
        var otherHistory = try append(try GroupLedgerForge.empty(node), .stopped(definition.anchor, reason: stopReason), at: 1)
        otherHistory = try append(otherHistory, .resumed(definition.anchor), at: 2)
        otherHistory = try append(otherHistory, .stopped(definition.anchor, reason: stopReason), at: 3)
        for (candidate, expected) in [(older, GroupLedgerVerdict.sequenceRegression), (otherHistory, .brokenChain),
                                      (GroupLedger(records: start.records, head: older.head), .brokenChain)] {
            do {
                try await book.reopen(on: candidate)
                XCTFail("reopened on a ledger that is not the stored one")
            } catch {
                XCTAssertEqual(error as? GroupLedgerError, .notValid(expected))
            }
            let still = await book.reading
            XCTAssertEqual(still, .unavailable)
        }

        // What storage holds decides: the resume is there.
        let written = await stored.ledgers
        XCTAssertEqual(written.count, 1)
        let held = try XCTUnwrap(written.last)
        try await book.reopen(on: held)
        guard case .verified(let after) = await book.reading else { return XCTFail("not reopened") }
        XCTAssertEqual(after.records.last?.kind, .resumed)
        XCTAssertNil(after.group(definition.anchor)?.stop)
        // And the book goes on from there.
        do {
            try await book.append(.resumed(definition.anchor), actor: node.descriptor, now: t0.addingTimeInterval(5))
            XCTFail("resumed twice")
        } catch {
            XCTAssertEqual(error as? GroupLedgerError, .refused(.notStopped))
        }

        // Had the write not landed, the same reading says so.
        let second = try GroupLedgerBook(opening: start, nodeKey: node.descriptor, sign: { node.sign($0) },
                                         store: { _, _ in throw CocoaError(.fileWriteUnknown) })
        do {
            try await second.append(.resumed(definition.anchor), actor: node.descriptor, now: t0.addingTimeInterval(4))
            XCTFail("a failed write was reported as stored")
        } catch {
            XCTAssertEqual(error as? GroupLedgerError, .outcomeUnknown)
        }
        try await second.reopen(on: start)
        guard case .verified(let unchanged) = await second.reading else { return XCTFail("not reopened") }
        XCTAssertNotNil(unchanged.group(definition.anchor)?.stop)
    }

    /// The receipt comes from the append itself, so another group's record
    /// landing right after the founding does not take it away.
    func testAFoundingReceiptSurvivesTheAppendsThatFollow() async throws {
        let definition = try await pinned()
        let seal = try definition.unsignedSeal()
        let node = self.node
        let t0 = self.t0
        let cells = try append(try GroupLedgerForge.empty(node), .cells(of: definition, groupCellUUID: groupCell, vaultCellUUID: vaultCell), at: 1)
        let book = try GroupLedgerBook(
            opening: cells, nodeKey: node.descriptor,
            sign: { data in
                for _ in 0..<5 { await Task.yield() }
                return node.sign(data)
            },
            store: { _, _ in })
        // The founding and eight other groups' stops wait at the gate together.
        let found = try await withTimeout(seconds: 60, "founding among other appends") {
            try await withThrowingTaskGroup(of: GroupLedgerAppended.self) { group in
                group.addTask {
                    try await book.append(.active(definition), actor: node.descriptor, now: t0.addingTimeInterval(2))
                }
                for index in 0..<8 {
                    group.addTask {
                        try await book.append(.stopped(try GroupAnchor(slug: "busy-\(index)"), reason: "Stopped by task \(index)"),
                                              actor: node.descriptor, now: t0.addingTimeInterval(2))
                    }
                }
                var found: GroupLedgerAppended?
                for try await appended in group where appended.record.kind == .active { found = appended }
                return found
            }
        }
        let founding = try XCTUnwrap(found)
        // One more, so that the founding is certainly not the head.
        try await book.append(.stopped(try GroupAnchor(slug: "busy-last"), reason: stopReason), actor: node.descriptor, now: t0.addingTimeInterval(3))
        guard case .verified(let live) = await book.reading else { return XCTFail("the book's ledger does not verify") }
        XCTAssertEqual(live.records.count, 11)
        XCTAssertNotEqual(live.records.last?.kind, .active)
        XCTAssertNil(live.receipt(for: seal), "the view alone can no longer issue it")

        XCTAssertEqual(founding.record.kind, .active)
        XCTAssertEqual(founding.head.sequence, founding.record.sequence)
        XCTAssertEqual(founding.head.headHash, try founding.record.recordHash())
        let receipt = try XCTUnwrap(founding.receipt(for: seal))
        XCTAssertTrue(receipt.isIssued(by: node.descriptor))
        XCTAssertEqual(live.verdict(on: receipt), .valid)
        XCTAssertEqual(try view(cells).verdict(on: receipt), .truncated)
        // Only the active record of the sealed group gives one.
        let otherSeal = try await ledgerDefinition().unsignedSeal()
        XCTAssertNil(founding.receipt(for: otherSeal))
        let stop = try await book.append(.stopped(definition.anchor, reason: stopReason), actor: node.descriptor, now: t0.addingTimeInterval(4))
        XCTAssertNil(stop.receipt(for: seal))
    }

    private actor SignerSwitch {
        enum Mode { case node, other, fails }
        var mode = Mode.node
        func set(_ mode: Mode) { self.mode = mode }
    }

    // MARK: The committed fixtures

    /// Each committed `group.ledger-verdict.*` case, from its own bytes: the
    /// records, head, node key and known heads in the file give the verdict
    /// in the file.
    func testCommittedLedgerVerdictFixtures() throws {
        let directory = InteropFixturesV1Tests.fixtureDirectory
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(
            with: Data(contentsOf: directory.appendingPathComponent("manifest.json"))) as? [String: Any])
        let ids = try XCTUnwrap(manifest["cases"] as? [[String: Any]])
            .compactMap { $0["id"] as? String }
            .filter { $0.hasPrefix("group.ledger-verdict.") }
        XCTAssertGreaterThanOrEqual(ids.count, 12)
        var seen = Set<String>()
        for id in ids {
            let file = try XCTUnwrap(JSONSerialization.jsonObject(
                with: Data(contentsOf: directory.appendingPathComponent("\(id).json"))) as? [String: Any])
            let encoded = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(file["encodedBase64"] as? String)))
            let input = try JSONDecoder().decode(InteropFixturesV1Tests.GroupLedgerVerdictInput.self, from: encoded)
            let expected = try XCTUnwrap((file["expect"] as? [String: Any])?["verdict"] as? String)
            let verdict = verifyGroupLedger(
                records: input.records, head: input.head, nodeKey: input.nodeKey, knownHeads: input.knownHeads)
            XCTAssertEqual(verdict.rawValue, expected, id)
            seen.insert(verdict.rawValue)
        }
        XCTAssertEqual(seen, Set(GroupLedgerVerdict.allCases.map(\.rawValue)), "every verdict has a committed case")
    }
}
