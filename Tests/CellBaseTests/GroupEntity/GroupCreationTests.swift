// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
import CellBaseTestSupport
@_spi(Testing) @_spi(CellRuntimeRecovery) @testable import CellBase

// Creation from the directory, `create.*` (design §7 "Created group", §8
// "GroupDirectoryCell", G10, G16). Shipped `.closed`; these suites open it.
//   closed unless the host opens it             testCreationIsClosedUntilTheHostOpensIt
//   no creation on an ephemeral key store       testCreationNeedsADurableKeyStore
//   reserve, confirm, found, restart            testACreatorCreatesAGroupWithoutARestart
//   a fresh authentication over its challenge   testConfirmNeedsAFreshAuthenticationOverItsOwnChallenge
//   one open reservation, a limit per creator   testACreatorHoldsOneReservationAndNoMoreThanTheLimit
//   an expired reservation gives all back       testAnExpiredReservationIsReleasedAndItsKeysWithdrawn
//   names are taken once, folded                testNamesAreTakenOnce
//   a mistyped creation makes no key            testAMistypedCreationMakesNoKeyAndLeavesTheSlugFree
//   incomplete creation: founded or abandoned   testAnIncompleteCreationIsFoundedInItsWindowOrAbandoned
final class GroupCreationTests: GroupDirectoryTestCase {

    private var verifier: StubFreshAuthVerifier!

    override func setUp() async throws {
        try await super.setUp()
        verifier = StubFreshAuthVerifier()
    }

    override func tearDown() async throws {
        verifier = nil
        try await super.tearDown()
    }

    /// A node whose host opens creation to whom the node owner admits.
    private func openCreation(limit: Int = 3) async throws {
        creation = .nodeOwnerApproval(maxGroupsPerCreator: limit)
        freshAuthVerifier = verifier
        try await startNode([])
    }

    private func creator(_ name: String) async throws -> Identity {
        let person = await identity("creator:\(name)", displayName: name)
        let awaited1 = try await admitToDirectory(person, creation: true, approvedBy: nodeOwner)
        XCTAssertEqual(awaited1, .signed)
        return person
    }

    private func prepare(_ slug: String, _ name: String, as person: Identity) async throws -> Object {
        try await directorySet(GroupDirectoryContract.createPrepare, [
            DirectoryField.slug: .string(slug), DirectoryField.displayName: .string(name),
        ], as: person)
    }

    private func prepareRefusal(_ slug: String, _ name: String, as person: Identity) async -> String? {
        await directoryRefusal { try await self.prepare(slug, name, as: person) }
    }

    private func confirmPayload(
        _ prepared: Object, as person: Identity, evidence override: IdentityLinkFreshAuthEvidence? = nil
    ) throws -> Object {
        guard case .data(let challenge)? = prepared[DirectoryField.challenge],
              case .data(let sealHash)? = prepared[DirectoryField.sealHash],
              case .string(let anchorID)? = prepared[DirectoryField.anchorID] else {
            throw GroupEntityTestFailure(what: "create.prepare answered \(prepared)")
        }
        let evidence = override ?? self.evidence(challenge: challenge, approver: person)
        return [
            DirectoryField.anchorID: .string(anchorID),
            DirectoryField.sealHash: .data(sealHash),
            DirectoryField.evidenceJSON: .data(try JSONEncoder().encode(evidence)),
        ]
    }

    @discardableResult
    private func confirm(_ prepared: Object, as person: Identity) async throws -> Object {
        try await directorySet(GroupDirectoryContract.createConfirm, try confirmPayload(prepared, as: person), as: person)
    }

    private func confirmRefusal(_ payload: Object, as person: Identity) async -> String? {
        await directoryRefusal {
            try await self.directorySet(GroupDirectoryContract.createConfirm, payload, as: person)
        }
    }

    private func reservedAnchor(of prepared: Object) throws -> GroupAnchor {
        guard case .string(let id)? = prepared[DirectoryField.anchorID] else {
            throw GroupEntityTestFailure(what: "no anchor in \(prepared)")
        }
        return try XCTUnwrap(try ledgerView().groups.first { $0.anchor.id == id }?.anchor)
    }

    private func kinds(_ anchor: GroupAnchor) throws -> [GroupLedgerRecord.Kind] {
        try ledgerView().records.filter { $0.anchor == anchor }.map(\.kind)
    }

    private func keysWithdrawn(_ definition: GroupDefinition) async -> Bool {
        (try? await custody.custodian(for: definition.anchor, expecting: definition.custodianKey)) == nil
    }

    // MARK: Tests

    func testCreationIsClosedUntilTheHostOpensIt() async throws {
        try await startNode([])
        let person = try await identity("creator:closed")
        let awaited2 = try await admitToDirectory(person, creation: true, approvedBy: nodeOwner)
        XCTAssertNotEqual(awaited2, .signed,
                          "a contract with create grants while creation is closed")
        let before = vault.createdContexts
        // Nobody holds the grants, the node owner included; the host itself
        // refuses as well.
        for requester in [person, nodeOwner!] {
            let awaited3 = await prepareRefusal("closed-group", "Closed group", as: requester)
            XCTAssertNotNil(awaited3, "a prepare went through while creation is closed")
        }
        do {
            _ = try await host.prepareCreation(
                displayName: "Closed group", slug: "closed-group",
                ownershipTemplateID: OwnershipAgreement.oneAlone.templateID, creator: try descriptor(person))
            XCTFail("the host prepared a creation while closed")
        } catch let error as GroupDirectoryError {
            XCTAssertEqual(error.reasonCode, "creation_closed")
        }

        // Open, but with no way to check a fresh authentication: still no.
        creation = .nodeOwnerApproval(maxGroupsPerCreator: 2)
        freshAuthVerifier = nil
        try await startNode([])
        let admitted = try await creator("unchecked")
        let made = vault.createdContexts
        XCTAssertEqual(made, before + ["creator:unchecked"])
        let awaited4 = await prepareRefusal("closed-group", "Closed group", as: admitted)
        XCTAssertEqual(awaited4, "fresh_auth_unavailable")
        XCTAssertEqual(vault.createdContexts, made, "a refused prepare made an identity")
        XCTAssertEqual(try ledgerView().records, [])
    }

    /// Design §7 "Limits on creation": without `durability == .durable`
    /// the directory refuses `create.prepare` with `key_store_not_durable`,
    /// before any identity, key or ledger record is made. `declare.prepare`
    /// has no such rule: it is the node owner's own act, and its file can be
    /// pinned.
    func testCreationNeedsADurableKeyStore() async throws {
        custodyDurable = false
        try await openCreation()
        XCTAssertEqual(custody.durability, .ephemeral)
        let person = try await creator("ephemeral")
        let policy = try await directoryGet(GroupDirectoryContract.policy, as: person)
        XCTAssertEqual(policy[DirectoryField.keyDurability], .string("ephemeral"))
        let made = vault.createdContexts
        let refused = await prepareRefusal("fleeting-group", "Fleeting group", as: person)
        XCTAssertEqual(refused, "key_store_not_durable")
        do {
            _ = try await host.prepareCreation(
                displayName: "Fleeting group", slug: "fleeting-group",
                ownershipTemplateID: OwnershipAgreement.oneAlone.templateID, creator: try descriptor(person))
            XCTFail("the host prepared a creation on an ephemeral key store")
        } catch let error as GroupDirectoryError {
            XCTAssertEqual(error.reasonCode, "key_store_not_durable")
        }
        XCTAssertEqual(vault.createdContexts, made, "a refused prepare made an identity")
        XCTAssertEqual(try ledgerView().records, [], "a refused prepare reserved")

        // The same node with a durable key store prepares it.
        custodyDurable = true
        try await startNode([])
        let durable = try await creator("durable")
        let prepared = try await prepare("fleeting-group", "Fleeting group", as: durable)
        XCTAssertEqual(prepared[DirectoryField.anchorID], .string("entity:g-fleeting-group"))
    }

    func testACreatorCreatesAGroupWithoutARestart() async throws {
        try await openCreation()
        let policy = try await directoryGet(GroupDirectoryContract.policy, as: try await creator("ada"))
        XCTAssertEqual(policy[DirectoryField.creation], .string("node_owner_approval"))
        // Without the node owner's approval nobody holds the create grants.
        let unapproved = try await identity("creator:unapproved")
        let awaited5 = try await admitToDirectory(unapproved, creation: true)
        XCTAssertNotEqual(awaited5, .signed)
        let awaited6 = await prepareRefusal("chess-club", "Chess club", as: unapproved)
        XCTAssertNotNil(awaited6)

        let ada = try await creator("ada")
        let prepared = try await prepare("chess-club", "Chess club", as: ada)
        XCTAssertEqual(prepared[DirectoryField.anchorID], .string("entity:g-chess-club"))
        let anchor = try reservedAnchor(of: prepared)
        XCTAssertEqual(try kinds(anchor), [.reserved])
        XCTAssertEqual(try ledgerView().group(anchor)?.creator, try descriptor(ada))

        let confirmed = try await confirm(prepared, as: ada)
        XCTAssertEqual(confirmed[DirectoryField.status], .string("ready"))
        XCTAssertEqual(try kinds(anchor), [.reserved, .cells, .active])
        XCTAssertEqual(verifier.calls.map(\.approverUUID), [ada.uuid])
        let status = await host.status(of: anchor)
        XCTAssertEqual(status, .ready)

        let mine = try await myGroups(as: ada)
        XCTAssertEqual(mine.map { $0[DirectoryField.anchorID] }, [.string(anchor.id)])
        XCTAssertEqual(mine.first?[DirectoryField.status], .string("ready"))
        let receipt = try receipt(in: try XCTUnwrap(mine.first))
        let awaited7 = try await verdict(receipt, as: ada)
        XCTAssertEqual(awaited7, "valid")

        // The creator is the group's one founder and owner.
        let definition = try XCTUnwrap(try ledgerView().group(anchor)?.declaration?.definition)
        XCTAssertEqual(definition.founders, [try descriptor(ada)])
        let foundGroup = await liveGroup(definition)
        let group = try XCTUnwrap(foundGroup)
        let joined = await admit(ada, to: group)
        XCTAssertEqual(joined, .signed)
        let state = try await groupState(group, as: ada)
        XCTAssertEqual(state[GroupState.phase], .string("ready"))

        // A new process runs it from the ledger alone.
        let report = try await startNode([])
        XCTAssertEqual(report.status(of: anchor), .ready)
        let awaited8 = try await admitToDirectory(ada, creation: true, approvedBy: nodeOwner)
        XCTAssertEqual(awaited8, .signed)
        let awaited9 = try await myGroups(as: ada).first?[DirectoryField.status]
        XCTAssertEqual(awaited9, .string("ready"))
        XCTAssertEqual(try kinds(anchor), [.reserved, .cells, .active])
    }

    func testConfirmNeedsAFreshAuthenticationOverItsOwnChallenge() async throws {
        try await openCreation()
        let ada = try await creator("ada")
        let bo = try await creator("bo")
        let prepared = try await prepare("chess-club", "Chess club", as: ada)
        let anchor = try reservedAnchor(of: prepared)
        let good = try confirmPayload(prepared, as: ada)

        // Another creator cannot confirm Ada's reservation, even with her
        // evidence.
        let awaited10 = await confirmRefusal(good, as: bo)
        XCTAssertEqual(awaited10, "reservation_not_found")
        // Another seal than the one prepared.
        var otherSeal = good
        otherSeal[DirectoryField.sealHash] = .data(Data(repeating: 7, count: 32))
        let awaited11 = await confirmRefusal(otherSeal, as: ada)
        XCTAssertEqual(awaited11, "seal_hash_differs")
        // Evidence over another challenge.
        let wrongChallenge = try confirmPayload(
            prepared, as: ada, evidence: evidence(challenge: Data(repeating: 1, count: 32), approver: ada))
        let awaited12 = await confirmRefusal(wrongChallenge, as: ada)
        XCTAssertEqual(awaited12, GroupApprovalNonceRefusal.challengeMismatch.rawValue)
        // The challenge was spent on that answer: the right evidence comes
        // too late.
        let awaited13 = await confirmRefusal(good, as: ada)
        XCTAssertEqual(awaited13, GroupApprovalNonceRefusal.missing.rawValue)

        // A new challenge for the same reservation; a passkey that fails.
        let again = try await prepare("chess-club", "Chess club", as: ada)
        XCTAssertEqual(again[DirectoryField.reservationExpiresAt], prepared[DirectoryField.reservationExpiresAt])
        XCTAssertNotEqual(again[DirectoryField.challenge], prepared[DirectoryField.challenge])
        verifier.accepting = false
        let awaited14 = await confirmRefusal(try confirmPayload(again, as: ada), as: ada)
        XCTAssertEqual(awaited14, "fresh_auth_failed")
        XCTAssertEqual(try kinds(anchor), [.reserved], "a refused confirm recorded cells")

        // Used once, the challenge does not answer a second time.
        verifier.accepting = true
        let third = try await prepare("chess-club", "Chess club", as: ada)
        let payload = try confirmPayload(third, as: ada)
        let confirmed = try await directorySet(GroupDirectoryContract.createConfirm, payload, as: ada)
        XCTAssertEqual(confirmed[DirectoryField.status], .string("ready"))
        let awaited15 = await confirmRefusal(payload, as: ada)
        XCTAssertNotNil(awaited15, "the same confirm went through twice")
        XCTAssertEqual(try kinds(anchor), [.reserved, .cells, .active])
    }

    func testACreatorHoldsOneReservationAndNoMoreThanTheLimit() async throws {
        try await openCreation(limit: 2)
        let ada = try await creator("ada")
        let first = try await prepare("first-group", "First group", as: ada)
        let awaited16 = await prepareRefusal("second-group", "Second group", as: ada)
        XCTAssertEqual(awaited16, "reservation_open")
        let awaited17 = await prepareRefusal("first-group", "Another name", as: ada)
        XCTAssertEqual(awaited17, "reservation_open")
        try await confirm(first, as: ada)
        try await confirm(try await prepare("second-group", "Second group", as: ada), as: ada)
        let before = vault.createdContexts
        let awaited18 = await prepareRefusal("third-group", "Third group", as: ada)
        XCTAssertEqual(awaited18, "creation_limit")

        // The limit is the ledger's: a new process counts the same.
        try await startNode([])
        let again = try await creator("ada")
        XCTAssertEqual(again.uuid, ada.uuid)
        let awaited19 = await prepareRefusal("third-group", "Third group", as: ada)
        XCTAssertEqual(awaited19, "creation_limit")
        XCTAssertEqual(vault.createdContexts, before, "a refused prepare made keys")
        // Another creator is not counted against hers.
        let bo = try await creator("bo")
        _ = try await prepare("third-group", "Third group", as: bo)

        // Cancelled, a reservation counts no more.
        try await directorySet(GroupDirectoryContract.createCancel,
                               [DirectoryField.anchorID: .string("entity:g-third-group")], as: bo)
        XCTAssertEqual(try kinds(try GroupAnchor(slug: "g-third-group")), [.reserved, .released])
        _ = try await prepare("fourth-group", "Fourth group", as: bo)
        let notHers = await directoryRefusal {
            try await self.directorySet(GroupDirectoryContract.createCancel,
                                        [DirectoryField.anchorID: .string("entity:g-fourth-group")], as: ada)
        }
        XCTAssertEqual(notHers, "reservation_not_found")
        let founded = await directoryRefusal {
            try await self.directorySet(GroupDirectoryContract.createCancel,
                                        [DirectoryField.anchorID: .string("entity:g-first-group")], as: ada)
        }
        XCTAssertEqual(founded, "cells_already_recorded")
    }

    func testAnExpiredReservationIsReleasedAndItsKeysWithdrawn() async throws {
        try await openCreation()
        let ada = try await creator("ada")
        let prepared = try await prepare("chess-club", "Chess club", as: ada)
        let anchor = try reservedAnchor(of: prepared)
        let definition = try XCTUnwrap(try ledgerView().group(anchor)?.declaration?.definition)
        let awaited20 = await keysWithdrawn(definition)
        XCTAssertFalse(awaited20)

        clock.now = clock.now.addingTimeInterval(GroupLedgerRecord.maximumReservation + 1)
        let awaited21 = await confirmRefusal(try confirmPayload(prepared, as: ada), as: ada)
        XCTAssertEqual(awaited21, "reservation_expired")
        XCTAssertEqual(try kinds(anchor), [.reserved])

        // The next prepare gives it back, and the creator may start again.
        let next = try await prepare("other-club", "Other club", as: ada)
        XCTAssertEqual(try kinds(anchor), [.reserved, .released])
        let awaited22 = await keysWithdrawn(definition)
        XCTAssertTrue(awaited22, "the keys of a released reservation are still served")
        try await confirm(next, as: ada)
        let awaited23 = try await myGroups(as: ada).map { $0[DirectoryField.anchorID] }
        XCTAssertEqual(awaited23, [.string("entity:g-other-club")])

        // A start gives back what ran out while the node was down.
        let bo = try await creator("bo")
        let late = try await prepare("late-club", "Late club", as: bo)
        let lateAnchor = try reservedAnchor(of: late)
        clock.now = clock.now.addingTimeInterval(GroupLedgerRecord.maximumReservation + 1)
        let report = try await startNode([])
        XCTAssertNil(report.group(lateAnchor))
        XCTAssertEqual(try kinds(lateAnchor), [.reserved, .released])
    }

    func testNamesAreTakenOnce() async throws {
        try await openCreation()
        let ada = try await creator("ada")
        let bo = try await creator("bo")
        try await confirm(try await prepare("chess-club", "Chess Club", as: ada), as: ada)
        let before = vault.createdContexts
        let awaited24 = await prepareRefusal("chess-club", "Something else", as: bo)
        XCTAssertEqual(awaited24, "slug_taken")
        let awaited25 = await prepareRefusal("chess-two", "  chess   CLUB ", as: bo)
        XCTAssertEqual(awaited25, "display_name_taken")
        let awaited26 = await prepareRefusal("x", "Too short", as: bo)
        XCTAssertEqual(awaited26, "invalid_payload")
        XCTAssertEqual(vault.createdContexts, before)

        // A reservation holds its names while it is open.
        _ = try await prepare("go-club", "Go club", as: bo)
        let awaited27 = await prepareRefusal("go-club-2", "GO CLUB", as: ada)
        XCTAssertEqual(awaited27, "display_name_taken")
    }

    func testAMistypedCreationMakesNoKeyAndLeavesTheSlugFree() async throws {
        try await openCreation()
        let ada = try await creator("ada")
        let before = vault.createdContexts
        let long = await prepareRefusal(
            "typo-club", String(repeating: "t", count: GroupDefinition.maximumDisplayNameLength + 1), as: ada)
        XCTAssertEqual(long, "invalid_definition")
        let quorum = await directoryRefusal {
            try await self.directorySet(GroupDirectoryContract.createPrepare, [
                DirectoryField.slug: .string("typo-club"), DirectoryField.displayName: .string("Typo club"),
                DirectoryField.ownershipTemplateID: .string(OwnershipAgreement.twoOfThree.templateID),
            ], as: ada)
        }
        XCTAssertEqual(quorum, "invalid_definition", "one creator cannot meet two of three")
        XCTAssertEqual(vault.createdContexts, before, "a refused prepare made an identity")
        XCTAssertNil(try ledgerView().group(try GroupAnchor(slug: "g-typo-club")))

        // Corrected, the slug is free.
        let prepared = try await prepare("typo-club", "Typo club", as: ada)
        XCTAssertEqual(prepared[DirectoryField.anchorID], .string("entity:g-typo-club"))
        XCTAssertEqual(vault.createdContexts.count, before.count + 2)
    }

    func testAnIncompleteCreationIsFoundedInItsWindowOrAbandoned() async throws {
        try await openCreation()
        let ada = try await creator("ada")

        // The process stops after a confirm recorded and built the cells and
        // before the creator founded the group.
        func confirmFailingAfterTheCheck(_ prepared: Object) async throws -> GroupDefinition {
            guard case .data(let sealHash)? = prepared[DirectoryField.sealHash],
                  case .data(let challenge)? = prepared[DirectoryField.challenge] else {
                throw GroupEntityTestFailure(what: "create.prepare answered \(prepared)")
            }
            _ = try await host.buildConfirmedCells(
                anchor: try reservedAnchor(of: prepared), sealHash: sealHash,
                evidence: evidence(challenge: challenge, approver: ada), creator: ada)
            let anchor = try reservedAnchor(of: prepared)
            XCTAssertEqual(try kinds(anchor), [.reserved, .cells])
            return try XCTUnwrap(try ledgerView().group(anchor)?.declaration?.definition)
        }

        // Within the reservation, across a restart, the creator founds it
        // through the group cell.
        let completed = try await confirmFailingAfterTheCheck(try await prepare("chess-club", "Chess club", as: ada))
        let report = try await startNode([])
        XCTAssertEqual(report.status(of: completed.anchor), .awaitingGenesis)
        let stage = try await declaredStage(completed, founders: [ada])
        try await createGroupThroughTheGroupCell(stage)
        XCTAssertEqual(try kinds(completed.anchor), [.reserved, .cells, .active])
        clock.now = clock.now.addingTimeInterval(GroupLedgerRecord.maximumReservation + 1)
        let later = try await startNode([])
        XCTAssertEqual(later.status(of: completed.anchor), .ready, "a founded group was abandoned")

        // Not founded before the reservation ran out: abandoned at the next
        // start, its keys withdrawn and its names never used again.
        _ = try await creator("ada")
        let abandoned = try await confirmFailingAfterTheCheck(try await prepare("go-club", "Go club", as: ada))
        clock.now = clock.now.addingTimeInterval(GroupLedgerRecord.maximumReservation + 1)
        let after = try await startNode([])
        XCTAssertEqual(after.status(of: abandoned.anchor), .refused(.definitionConflict))
        XCTAssertEqual(try kinds(abandoned.anchor), [.reserved, .cells, .abandoned])
        let awaited28 = await keysWithdrawn(abandoned)
        XCTAssertTrue(awaited28)
        let again = try await startNode([])
        XCTAssertEqual(try kinds(abandoned.anchor), [.reserved, .cells, .abandoned], "abandoned twice")
        XCTAssertNil(again.group(abandoned.anchor), "a later start serves an abandoned group")
        _ = try await creator("ada")
        let awaited29 = await prepareRefusal("go-club", "Another go club", as: ada)
        XCTAssertEqual(awaited29, "slug_taken")
        let awaited30 = await prepareRefusal("go-club-2", "Go club", as: ada)
        XCTAssertEqual(awaited30, "display_name_taken")
        let awaited31 = try await myGroups(as: ada).map { $0[DirectoryField.anchorID] }
        XCTAssertEqual(awaited31, [.string(completed.anchor.id)])
    }
}
