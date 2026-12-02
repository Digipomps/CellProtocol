// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
import CellBaseTestSupport
@_spi(Testing) @_spi(CellRuntimeRecovery) @testable import CellBase

/// A host's own name mapping, as `GroupHostAdapters.additionalNameAuthority`.
/// It records every name it is asked about.
final class RecordingNameAuthority: GroupNameAuthority, @unchecked Sendable {
    private let lock = NSLock()
    private var mappedNames: Set<String> = []
    private var silent = false
    private var askedNames: [String] = []

    func map(_ names: String...) {
        lock.lock(); defer { lock.unlock() }
        mappedNames.formUnion(names)
    }

    func stopAnswering() {
        lock.lock(); defer { lock.unlock() }
        silent = true
    }

    var asked: [String] {
        lock.lock(); defer { lock.unlock() }
        return askedNames
    }

    func mapping(forCellNamed name: String) async -> GroupNameMapping {
        lock.lock(); defer { lock.unlock() }
        askedNames.append(name)
        if silent { return .unavailable }
        return mappedNames.contains(name) ? .mapped : .notMapped
    }
}

// The host's own name authority beside the node ledger (design §4 "Restore
// after restart", §5). A cell name it holds and the ledger does not is a
// collision, and so is a name it does not answer for.
//   asked at start, a held name refuses      testAStartRefusesACellNameTheHostsAuthorityHolds
//   asked at start, a free name starts       testAStartAsksTheHostsAuthorityAndAFreeNameStarts
//   silence is no answer                     testAnAuthorityThatDoesNotAnswerRefusesTheGroup
//   recorded cells are the ledger's          testAGroupWhoseCellsTheLedgerRecordsIsRestoredWhateverTheHostSays
//   a ledger that cannot be read or verified testALedgerThatCannotBeReadOrVerifiedIsTheRefusalNotANameCollision
//   declare.prepare                          testPrepareRefusesASlugWhoseCellNameTheHostHolds
//   declare.confirm                          testConfirmRefusesANameTheHostTookAfterThePrepare
final class GroupNameAuthorityTests: GroupDirectoryTestCase {
    private var authority = RecordingNameAuthority()

    override func setUp() async throws {
        authority = RecordingNameAuthority()
        try await super.setUp()
    }

    override func makeAdapters(custody: any OrganizationKeyCustodyProviding) -> GroupHostAdapters {
        let base = super.makeAdapters(custody: custody)
        return GroupHostAdapters(
            freshAuth: base.freshAuth,
            recipients: base.recipients,
            custody: base.custody,
            nodeAnchor: base.nodeAnchor,
            ledgerAnchoring: base.ledgerAnchoring,
            creation: base.creation,
            delivery: base.delivery,
            additionalNameAuthority: authority)
    }

    func testAStartRefusesACellNameTheHostsAuthorityHolds() async throws {
        let parties = try await makeParties()
        let definition = try groupDefinition(parties)
        authority.map(FixtureGroup.cellName)

        let error = try await startNodeFailing([definition])
        XCTAssertEqual(error, .group(definition.anchor, .definitionConflict))
        XCTAssertTrue(authority.asked.contains(FixtureGroup.cellName), "the host's authority was not asked")
        let liveGroup = await liveGroup(definition)
        let liveVault = await liveVault(definition)
        XCTAssertNil(liveGroup, "a group cell was built over the host's stored cell")
        XCTAssertNil(liveVault)

        // Optional, the group is refused and the start goes on.
        let report = try await startNode([definition], options: GroupStartOptions(optional: [definition.anchor]))
        XCTAssertEqual(report.status(of: definition.anchor), .refused(.definitionConflict))
        XCTAssertTrue(try ledgerView().records.filter { $0.anchor == definition.anchor }.isEmpty)
    }

    func testAStartAsksTheHostsAuthorityAndAFreeNameStarts() async throws {
        let parties = try await makeParties()
        let definition = try groupDefinition(parties)
        authority.map("SomeOtherCell")

        let report = try await startNode([definition], now: FixtureGroup.duringGenesis)
        XCTAssertEqual(report.status(of: definition.anchor), .awaitingGenesis)
        XCTAssertTrue(authority.asked.contains(FixtureGroup.cellName))
        XCTAssertTrue(authority.asked.contains(FixtureGroup.vaultCellName))
    }

    func testAnAuthorityThatDoesNotAnswerRefusesTheGroup() async throws {
        let parties = try await makeParties()
        let definition = try groupDefinition(parties)
        authority.stopAnswering()

        let error = try await startNodeFailing([definition])
        XCTAssertEqual(error, .group(definition.anchor, .definitionConflict))
        XCTAssertFalse(authority.asked.isEmpty)
    }

    func testAGroupWhoseCellsTheLedgerRecordsIsRestoredWhateverTheHostSays() async throws {
        let stage = try await startStage()
        // The host's own mapping now holds the group's cells too, as the
        // scaffold's does once they are stored.
        authority.map(FixtureGroup.cellName, FixtureGroup.vaultCellName)
        let restarted = try await restartStage(stage)
        XCTAssertEqual(restarted.report.status(of: stage.definition.anchor), .ready)
        XCTAssertEqual(restarted.stage.group.uuid, stage.group.uuid)
        XCTAssertEqual(restarted.stage.vault.uuid, stage.vault.uuid)
    }

    func testALedgerThatCannotBeReadOrVerifiedIsTheRefusalNotANameCollision() async throws {
        let stage = try await startStage(create: false)
        try await startNode([stage.definition])
        let directory = try XCTUnwrap(directoryCellUUID)
        let olderLedgerBytes = try XCTUnwrap(storage.storedBytes(uuid: directory))
        let restarted = try await stageOnCurrentNode(
            parties: stage.parties, definition: stage.definition, verifier: stage.verifier)
        try await createGroupThroughTheGroupCell(restarted)
        let goodBytes = try XCTUnwrap(storage.storedBytes(uuid: directory))
        // The host's own mapping holds the group's stored cells, as the
        // scaffold's does.
        authority.map(FixtureGroup.cellName, FixtureGroup.vaultCellName)

        func assertHeldAsTheLedgerRefusal(_ expected: GroupEntityRefusal, _ what: String, line: UInt = #line) async throws {
            let asked = authority.asked.count
            let report = try await startNode([stage.definition])
            XCTAssertEqual(report.ledgerRefusal, expected, what, line: line)
            XCTAssertEqual(report.status(of: stage.definition.anchor), .refused(expected), what, line: line)
            XCTAssertEqual(authority.asked.count, asked, "\(what): the host's authority was asked", line: line)
        }

        try storage.flipByte(uuid: directory, at: 60)
        try await assertHeldAsTheLedgerRefusal(.ledgerUnavailable, "a damaged ledger file")
        storage.replaceStoredBytes(uuid: directory, with: olderLedgerBytes)
        try await assertHeldAsTheLedgerRefusal(.ledgerInvalid, "a ledger cut back to an older head")

        storage.replaceStoredBytes(uuid: directory, with: goodBytes)
        let back = try await startNode([stage.definition])
        XCTAssertEqual(back.status(of: stage.definition.anchor), .ready)
    }

    private func prepare(_ slug: String, _ displayName: String, founder: Identity) async throws -> Object {
        try await directorySet(GroupDirectoryContract.declarePrepare, [
            DirectoryField.slug: .string(slug),
            DirectoryField.displayName: .string(displayName),
            DirectoryField.ownershipTemplateID: .string(OwnershipAgreement.oneAlone.templateID),
            DirectoryField.founders: .list([GroupEntityCell.descriptorValue(try descriptor(founder))]),
        ], as: nodeOwner)
    }

    func testPrepareRefusesASlugWhoseCellNameTheHostHolds() async throws {
        try await startNode([])
        let founder = try await identity("founder:runtime", displayName: "runtime founder")
        let names = GroupNames(derivedFrom: try GroupAnchor(slug: "chess-club"))
        authority.map(names.vault)
        let before = vault.createdContexts

        let refusal = await directoryRefusal { try await self.prepare("chess-club", "Chess club", founder: founder) }
        XCTAssertEqual(refusal, "slug_taken")
        XCTAssertTrue(authority.asked.contains(names.vault), "the host's authority was not asked")
        XCTAssertEqual(vault.createdContexts, before, "a refused prepare made an identity")
    }

    func testConfirmRefusesANameTheHostTookAfterThePrepare() async throws {
        try await startNode([])
        let founder = try await identity("founder:runtime", displayName: "runtime founder")
        let prepared = try await prepare("chess-club", "Chess club", founder: founder)
        guard case .data(let json)? = prepared[DirectoryField.definitionJSON] else {
            return XCTFail("declare.prepare gave no definition: \(prepared)")
        }
        let definition = try GroupDefinition.decodeRecorded(json)
        let records = try ledgerView().records.count
        // The host stores a cell under the group's name in between.
        authority.map(definition.names.group)

        let refusal = await directoryRefusal {
            try await self.directorySet(
                GroupDirectoryContract.declareConfirm, [DirectoryField.definitionJSON: .data(json)], as: self.nodeOwner)
        }
        XCTAssertEqual(refusal, GroupEntityRefusal.definitionConflict.rawValue)
        XCTAssertEqual(try ledgerView().records.count, records, "a refused declare wrote to the ledger")
        let liveGroup = await liveGroup(definition)
        XCTAssertNil(liveGroup)
    }
}
