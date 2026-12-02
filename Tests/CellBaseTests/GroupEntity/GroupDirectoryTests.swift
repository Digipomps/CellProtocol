// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
import CellBaseTestSupport
@_spi(Testing) @_spi(CellRuntimeRecovery) @testable import CellBase

// The node directory, `cell:///Groups` (design §7 "Declared group, without a
// restart", §8 "GroupDirectoryCell", G10, G16, G18).
//   registered by the host, open keys        testTheHostRegistersTheDirectoryAndItDescribesTheRequester
//   declare, found, restart                  testTheNodeOwnerDeclaresAGroupWithoutARestart
//   prepare makes keys only when free        testPrepareRefusesTakenNamesBeforeAnyKeyIsMade
//   genesis window                           testTheNodeOwnerOpensAGenesisWindowOnlyBeforeCells
//   stop and resume in the ledger            testStopAndResumeThroughTheDirectoryAreLedgerRecords
//   node owner only, on every write key      testNobodyButTheNodeOwnerWritesThroughTheDirectory
//   one's own groups only                    testGroupsMineShowsOnlyTheRequestersOwnGroups
//   receipts against a cut-back ledger       testAFoundersReceiptExposesALedgerCutBack
final class GroupDirectoryTests: GroupDirectoryTestCase {

    private static let reason = "Stopped by the node owner after a notice."

    func testTheHostRegistersTheDirectoryAndItDescribesTheRequester() async throws {
        try await startNode([])
        let stranger = try await identity("passer-by")
        let cell = try await directory(as: stranger)
        XCTAssertEqual(cell.uuid, directoryCellUUID, "cell:///Groups is the cell that holds the ledger")
        XCTAssertTrue(cell.host === host, "the directory answers for the host that opened its ledger")

        let described = try await cell.get(keypath: GroupDirectoryContract.describeIdentity, requester: stranger)
        XCTAssertEqual(described, GroupEntityCell.descriptorValue(try descriptor(stranger)))
        let admitted = try await cell.get(keypath: GroupDirectoryContract.admission, requester: stranger)
        XCTAssertEqual(admitted, .bool(true))

        // Under `.closed` admission is automatic on proof of key control and
        // grants reading and verifying, and nothing to create with.
        let withCreation = try await admitToDirectory(stranger, creation: true)
        XCTAssertEqual(withCreation, .rejected, "a contract with create grants under .closed")
        let reader = try await admitToDirectory(stranger)
        XCTAssertEqual(reader, .signed)
        let policy = try await directoryGet(GroupDirectoryContract.policy, as: stranger)
        XCTAssertEqual(policy[DirectoryField.creation], .string("closed"))
        XCTAssertEqual(policy[DirectoryField.maxGroupsPerCreator], .null)
        XCTAssertEqual(policy[DirectoryField.trustTier], .string("same_node"))
        XCTAssertEqual(policy[DirectoryField.testHost], .bool(true))
        let head = try await directoryGet(GroupDirectoryContract.head, as: stranger)
        XCTAssertEqual(head[DirectoryField.sequence], .integer(0))
        let awaited1 = try await myGroups(as: stranger)
        XCTAssertEqual(awaited1, [])

        // Without a contract nothing but the open keys answers.
        let other = try await identity("another-passer-by")
        let unread = await directoryRefusal { try await self.directoryGet(GroupDirectoryContract.mine, as: other) }
        XCTAssertNotNil(unread, "groups.mine answered without a contract")

        let state = try await directoryGet(GroupDirectoryContract.operateState, as: nodeOwner)
        XCTAssertEqual(rows(state[DirectoryField.groups]), [])
    }

    func testTheNodeOwnerDeclaresAGroupWithoutARestart() async throws {
        try await startNode([])
        let founder = try await identity("founder:runtime", displayName: "runtime founder")
        let declared = try await declareThroughTheDirectory(
            slug: "chess-club", displayName: "Chess club", founders: [founder])
        let definition = declared.definition
        let anchor = definition.anchor
        XCTAssertEqual(anchor.id, "entity:chess-club")
        XCTAssertEqual(definition.trust, .nodeLedger)
        XCTAssertEqual(definition.founders, [try descriptor(founder)])
        XCTAssertEqual(declared.answer[DirectoryField.status], .string("awaiting_genesis"))
        XCTAssertEqual(declared.answer[DirectoryField.trustTier], .string("same_node"))
        XCTAssertNotEqual(declared.answer[DirectoryField.genesisOpenUntil], .null)
        let kinds = try ledgerView().records.filter { $0.anchor == anchor }.map(\.kind)
        XCTAssertEqual(kinds, [.declared, .genesisOpened, .cells])
        XCTAssertTrue(try ledgerView().records.allSatisfy { $0.actor == (try descriptor(nodeOwner)) })

        // The founder founds it through the group cell, with no restart.
        let stage = try await declaredStage(definition, founders: [founder])
        try await createGroupThroughTheGroupCell(stage)
        let status = await host.status(of: anchor)
        XCTAssertEqual(status, .ready)
        XCTAssertEqual(try ledgerView().records.filter { $0.anchor == anchor }.last?.kind, .active)

        // The founder finds it in the directory, with a receipt that holds.
        let awaited2 = try await admitToDirectory(founder)
        XCTAssertEqual(awaited2, .signed)
        let mine = try await myGroups(as: founder)
        XCTAssertEqual(mine.map { $0[DirectoryField.anchorID] }, [.string(anchor.id)])
        XCTAssertEqual(mine.first?[DirectoryField.status], .string("ready"))
        XCTAssertEqual(mine.first?[DirectoryField.groupEndpoint], .string("cell:///Group-chess-club"))
        let receipt = try receipt(in: try XCTUnwrap(mine.first))
        XCTAssertTrue(receipt.isIssued(by: try descriptor(nodeOwner)))
        let awaited3 = try await verdict(receipt, as: founder)
        XCTAssertEqual(awaited3, "valid")

        // A new process runs it from the ledger alone: no file declares it.
        let report = try await startNode([])
        XCTAssertEqual(report.status(of: anchor), .ready)
        XCTAssertEqual(report.group(anchor)?.trustTier, .sameNode)
        let awaited4 = try await admitToDirectory(founder)
        XCTAssertEqual(awaited4, .signed)
        let again = try await myGroups(as: founder)
        XCTAssertEqual(again.first?[DirectoryField.status], .string("ready"))
        let awaited5 = try await verdict(receipt, as: founder)
        XCTAssertEqual(awaited5, "valid", "the receipt from before the restart")
        XCTAssertEqual(try self.receipt(in: try XCTUnwrap(again.first)), receipt, "the same receipt is minted again")

        // Declaring the same definition again changes nothing.
        let count = try ledgerView().records.count
        let restated = await host.declare(definition)
        XCTAssertEqual(restated, .ready)
        XCTAssertEqual(try ledgerView().records.count, count)
    }

    func testPrepareRefusesTakenNamesBeforeAnyKeyIsMade() async throws {
        let stage = try await startStage()
        let founder = try await identity("founder:other")
        let before = vault.createdContexts
        func prepare(_ slug: String, _ name: String) async -> String? {
            await directoryRefusal {
                try await self.directorySet(GroupDirectoryContract.declarePrepare, [
                    DirectoryField.slug: .string(slug),
                    DirectoryField.displayName: .string(name),
                    DirectoryField.ownershipTemplateID: .string(OwnershipAgreement.oneAlone.templateID),
                    DirectoryField.founders: .list([GroupEntityCell.descriptorValue(try self.descriptor(founder))]),
                ], as: self.nodeOwner)
            }
        }
        let awaited6 = await prepare(stage.definition.anchor.slug, "Something else")
        XCTAssertEqual(awaited6, "slug_taken")
        let awaited7 = await prepare("other-group", "  INFORMASJONSSYSTEMER (Ifi,   UiO) ")
        XCTAssertEqual(awaited7, "display_name_taken")
        let awaited8 = await prepare("g-made-here", "Made here")
        XCTAssertEqual(awaited8, "slug_reserved")
        let awaited9 = await prepare("x", "Too short")
        XCTAssertEqual(awaited9, "invalid_payload")
        XCTAssertEqual(vault.createdContexts, before, "a refused prepare made an identity")
        XCTAssertEqual(try ledgerView().records.count, 2, "a prepare wrote to the ledger")

        // A free slug gets keys, and still nothing in the ledger.
        let awaited10 = await prepare("other-group", "Other group")
        XCTAssertNil(awaited10)
        let anchor = try GroupAnchor(slug: "other-group")
        XCTAssertEqual(Set(vault.createdContexts).subtracting(before), [anchor.ownerContext, anchor.custodianContext])
        XCTAssertEqual(try ledgerView().records.count, 2)
        // The same slug again: the keys are not made twice.
        let awaited11 = await prepare("other-group", "Other group")
        XCTAssertEqual(awaited11, GroupKeyCustodyError.alreadyProvisioned.rawValue)
    }

    func testTheNodeOwnerOpensAGenesisWindowOnlyBeforeCells() async throws {
        let parties = try await makeParties()
        // A group from a start-time file whose file opens no window.
        let definition = try groupDefinition(parties, genesisOpenUntil: nil)
        freshAuthVerifier = StubFreshAuthVerifier()
        let report = try await startNode([definition])
        XCTAssertEqual(report.status(of: definition.anchor), .refused(.snapshotMissing))
        XCTAssertNil(report.group(definition.anchor)?.vaultCellUUID, "cells were built without a window")

        let stranger = try await identity("stranger")
        let refused = await directoryRefusal {
            try await self.directorySet(GroupDirectoryContract.genesisOpen,
                                        [DirectoryField.anchorID: .string(definition.anchor.id)], as: stranger)
        }
        XCTAssertNotNil(refused)
        XCTAssertNil(try ledgerView().group(definition.anchor), "a stranger opened a window")

        let opened = try await directorySet(GroupDirectoryContract.genesisOpen,
                                            [DirectoryField.anchorID: .string(definition.anchor.id)], as: nodeOwner)
        XCTAssertEqual(opened[DirectoryField.status], .string("awaiting_genesis"))
        let records = try ledgerView().records.filter { $0.anchor == definition.anchor }
        XCTAssertEqual(records.map(\.kind), [.genesisOpened, .cells])
        let window = try XCTUnwrap(records.first?.expiresAt.flatMap(GroupDefinition.date))
        XCTAssertEqual(window.timeIntervalSince(try XCTUnwrap(GroupDefinition.date(records[0].createdAt))),
                       GroupLedgerRecord.maximumGenesisWindow, "the window is the fixed 24 hours")

        let stage = try await stageOnCurrentNode(parties: parties, definition: definition, verifier: nil)
        try await createGroupThroughTheGroupCell(stage)
        let status = await host.status(of: definition.anchor)
        XCTAssertEqual(status, .ready)
        let late = await directoryRefusal {
            try await self.directorySet(GroupDirectoryContract.genesisOpen,
                                        [DirectoryField.anchorID: .string(definition.anchor.id)], as: self.nodeOwner)
        }
        XCTAssertEqual(late, "already_active")
        let unknown = await directoryRefusal {
            try await self.directorySet(GroupDirectoryContract.genesisOpen,
                                        [DirectoryField.anchorID: .string("entity:nobody-here")], as: self.nodeOwner)
        }
        XCTAssertEqual(unknown, "not_registered")
    }

    func testStopAndResumeThroughTheDirectoryAreLedgerRecords() async throws {
        let stage = try await startStage()
        let anchor = stage.definition.anchor
        let stopped = try await directorySet(GroupDirectoryContract.operateStop, [
            DirectoryField.anchorID: .string(anchor.id), DirectoryField.reason: .string(Self.reason),
        ], as: nodeOwner)
        XCTAssertEqual(stopped[DirectoryField.stopped], .bool(true))
        XCTAssertEqual(stopped[DirectoryField.recorded], .bool(true))
        XCTAssertEqual(try ledgerView().group(anchor)?.stop?.reason, Self.reason)
        let listed = rows(try await directoryGet(GroupDirectoryContract.operateState, as: nodeOwner)[DirectoryField.groups])
        XCTAssertEqual(listed.first?[DirectoryField.status], .string("stopped"))
        XCTAssertEqual(listed.first?[DirectoryField.recorded], .bool(true))

        // The stop is the ledger's: a new process starts stopped.
        let (_, report) = try await restartStage(stage)
        XCTAssertEqual(report.status(of: anchor), .stopped)
        let resumed = try await directorySet(
            GroupDirectoryContract.operateResume, [DirectoryField.anchorID: .string(anchor.id)], as: nodeOwner)
        XCTAssertEqual(resumed[DirectoryField.stopped], .bool(false))
        XCTAssertEqual(try ledgerView().records.filter { $0.anchor == anchor }.map(\.kind),
                       [.cells, .active, .stopped, .resumed])
        let (_, after) = try await restartStage(stage)
        XCTAssertEqual(after.status(of: anchor), .ready)

        let tooShort = await directoryRefusal {
            try await self.directorySet(GroupDirectoryContract.operateStop, [
                DirectoryField.anchorID: .string(anchor.id), DirectoryField.reason: .string("short"),
            ], as: self.nodeOwner)
        }
        XCTAssertEqual(tooShort, "invalid_payload")
        // A resume of a group that runs changes nothing.
        let count = try ledgerView().records.count
        let again = try await directorySet(
            GroupDirectoryContract.operateResume, [DirectoryField.anchorID: .string(anchor.id)], as: nodeOwner)
        XCTAssertEqual(again[DirectoryField.stopped], .bool(false))
        XCTAssertEqual(try ledgerView().records.count, count, "a resume of a running group wrote to the ledger")
    }

    func testNobodyButTheNodeOwnerWritesThroughTheDirectory() async throws {
        let stage = try await startStage()
        try await registerTrustedIssuers()
        let anchor = stage.definition.anchor
        let founder = stage.founder
        let awaited12 = try await admitToDirectory(founder)
        XCTAssertEqual(awaited12, .signed, "the founder holds the directory's contract")
        let stranger = try await identity("stranger")
        let others: [(String, Identity)] = [
            ("a founder with the directory's contract", founder),
            ("a stranger", stranger),
            ("the group's cell owner", stage.cellOwner),
            ("the group's custodian", stage.parties.custodian),
        ]
        let newFounder = try await identity("founder:would-be")
        let payloads: [String: Object] = [
            GroupDirectoryContract.declarePrepare: [
                DirectoryField.slug: .string("would-be"),
                DirectoryField.displayName: .string("Would be"),
                DirectoryField.ownershipTemplateID: .string(OwnershipAgreement.oneAlone.templateID),
                DirectoryField.founders: .list([GroupEntityCell.descriptorValue(try descriptor(newFounder))]),
            ],
            GroupDirectoryContract.declareConfirm: [
                DirectoryField.definitionJSON: .data(try stage.definition.with(trust: .nodeLedger).canonicalFileData()),
            ],
            GroupDirectoryContract.genesisOpen: [DirectoryField.anchorID: .string(anchor.id)],
            GroupDirectoryContract.operateStop: [
                DirectoryField.anchorID: .string(anchor.id), DirectoryField.reason: .string(Self.reason),
            ],
            GroupDirectoryContract.operateResume: [DirectoryField.anchorID: .string(anchor.id)],
            GroupDirectoryContract.trustList: [
                DirectoryField.anchorID: .string(anchor.id),
                DirectoryField.contextID: .string("membership"),
                DirectoryField.claimPath: .string("credentialSubject.role"),
                DirectoryField.expectedValue: .string("student"),
            ],
        ]
        XCTAssertEqual(Set(payloads.keys), Set(GroupDirectoryContract.nodeOwnerWrites), "every write key is tried")
        let ledgerBefore = try currentLedger()
        let contextsBefore = vault.createdContexts
        for (who, requester) in others {
            for key in GroupDirectoryContract.nodeOwnerWrites {
                let refusal = await directoryRefusal {
                    try await self.directorySet(key, try XCTUnwrap(payloads[key]), as: requester)
                }
                XCTAssertNotNil(refusal, "\(who) wrote \(key)")
            }
            let read = await directoryRefusal { try await self.directoryGet(GroupDirectoryContract.operateState, as: requester) }
            XCTAssertNotNil(read, "\(who) read operate.state")
            // Creation is closed: no key of it answers anybody.
            for key in GroupDirectoryContract.creationKeys {
                let refusal = await directoryRefusal {
                    try await self.directorySet(key, [DirectoryField.anchorID: .string("entity:g-nothing")], as: requester)
                }
                XCTAssertNotNil(refusal, "\(who) used \(key) while creation is closed")
            }
        }
        XCTAssertEqual(try currentLedger(), ledgerBefore, "a refused write reached the ledger")
        XCTAssertEqual(vault.createdContexts, contextsBefore, "a refused write made an identity")
        let status = await host.status(of: anchor)
        XCTAssertEqual(status, .ready)
        let trusted = try await TrustedIssuerReading(resolver: resolver, owner: nodeOwner).policies()
        XCTAssertEqual(trusted, [], "a refused trust.list reached TrustedIssuers")

        // The node owner's own call goes through.
        let stopped = try await directorySet(GroupDirectoryContract.operateStop, try XCTUnwrap(payloads[GroupDirectoryContract.operateStop]), as: nodeOwner)
        XCTAssertEqual(stopped[DirectoryField.stopped], .bool(true))
    }

    func testGroupsMineShowsOnlyTheRequestersOwnGroups() async throws {
        let stage = try await startStage()
        let second = try await secondGroup()
        try await startNode([stage.definition, second.definition])
        let secondFounder = try XCTUnwrap(second.parties.founders.first)
        let stranger = try await identity("stranger")
        for person in [stage.founder, secondFounder, stranger] {
            let awaited13 = try await admitToDirectory(person)
            XCTAssertEqual(awaited13, .signed)
        }
        let first = try await myGroups(as: stage.founder)
        XCTAssertEqual(first.map { $0[DirectoryField.anchorID] }, [.string(stage.definition.anchor.id)])
        XCTAssertEqual(first.first?[DirectoryField.status], .string("ready"))
        XCTAssertEqual(first.first?[DirectoryField.trustTier], .string("pinned"))
        XCTAssertNotEqual(first.first?[DirectoryField.receiptJSON], .null)
        let other = try await myGroups(as: secondFounder)
        XCTAssertEqual(other.map { $0[DirectoryField.anchorID] }, [.string(second.definition.anchor.id)])
        XCTAssertEqual(other.first?[DirectoryField.status], .string("awaiting_genesis"))
        XCTAssertEqual(other.first?[DirectoryField.receiptJSON], .null, "no receipt before founding")
        let awaited14 = try await myGroups(as: stranger)
        XCTAssertEqual(awaited14, [])
    }

    func testAFoundersReceiptExposesALedgerCutBack() async throws {
        let stage = try await startStage()
        // The node as it stood before the second group: its directory cell
        // file and its node anchor.
        let directoryUUID = try XCTUnwrap(directoryCellUUID)
        let storedDirectory = try XCTUnwrap(storage.storedBytes(uuid: directoryUUID))
        let anchorFile = anchorDirectory.appendingPathComponent(FileGroupNodeAnchorStore.fileName)
        let storedAnchor = try Data(contentsOf: anchorFile)

        let founder = try await identity("founder:later", displayName: "later founder")
        let declared = try await declareThroughTheDirectory(slug: "later-group", displayName: "Later group", founders: [founder])
        try await createGroupThroughTheGroupCell(try await declaredStage(declared.definition, founders: [founder]))
        let awaited15 = try await admitToDirectory(founder)
        XCTAssertEqual(awaited15, .signed)
        let founded = try await myGroups(as: founder)
        let receipt = try receipt(in: try XCTUnwrap(founded.first))
        let awaited16 = try await verdict(receipt, as: founder)
        XCTAssertEqual(awaited16, "valid")

        // Whoever holds the disk puts both back. On the same-node tier the
        // node itself does not see it; the founder's receipt does.
        storage.replaceStoredBytes(uuid: directoryUUID, with: storedDirectory)
        try storedAnchor.write(to: anchorFile)
        let report = try await startNode([stage.definition])
        XCTAssertNil(report.ledgerRefusal)
        XCTAssertNil(report.group(declared.definition.anchor), "the later group is gone with the cut")
        let awaited17 = try await admitToDirectory(founder)
        XCTAssertEqual(awaited17, .signed)
        let awaited18 = try await myGroups(as: founder)
        XCTAssertEqual(awaited18, [])
        let awaited19 = try await verdict(receipt, as: founder)
        XCTAssertEqual(awaited19, "truncated")

        // A receipt changed in any field holds together no more.
        var forged = try JSONSerialization.jsonObject(with: JSONEncoder().encode(receipt)) as? [String: Any]
        var head = try XCTUnwrap(forged?["head"] as? [String: Any])
        head["sequence"] = 1
        forged?["head"] = head
        let tampered = try JSONDecoder().decode(
            GroupFoundingReceipt.self, from: try JSONSerialization.data(withJSONObject: try XCTUnwrap(forged)))
        let awaited20 = try await verdict(tampered, as: founder)
        XCTAssertEqual(awaited20, "invalid")
    }
}

/// Reads the node's TrustedIssuers as its owner.
struct TrustedIssuerReading {
    let resolver: CellResolver
    let owner: Identity

    private func cell() async throws -> Meddle {
        let found = try await resolver.cellAtEndpoint(endpoint: "cell:///TrustedIssuers", requester: owner)
        return try XCTUnwrap(found as? Meddle)
    }

    func policies() async throws -> [Object] {
        guard case .list(let list) = try await cell().get(keypath: "trustedIssuers.policies", requester: owner) else {
            return []
        }
        return list.compactMap { if case .object(let object) = $0 { return object } else { return nil } }
    }

    func issuers() async throws -> [Object] {
        guard case .list(let list) = try await cell().get(keypath: "trustedIssuers.issuers", requester: owner) else {
            return []
        }
        return list.compactMap { if case .object(let object) = $0 { return object } else { return nil } }
    }
}
