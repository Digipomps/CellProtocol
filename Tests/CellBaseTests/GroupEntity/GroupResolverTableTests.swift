// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@_spi(Testing) @testable import CellBase

/// The groups one resolver hosts: one host per resolver, a group filed under
/// its cell owner key, and nothing two groups may share.
final class GroupResolverTableTests: GroupEntityPureTestCase {
    private var resolver: CellResolver!
    private var table: GroupResolverTable { resolver.groupTable }

    override func setUp() async throws {
        try await super.setUp()
        resolver = CellResolver.makeIsolatedForTesting()
    }

    override func tearDown() async throws {
        resolver = nil
        try await super.tearDown()
    }

    // MARK: Helpers

    private func adapters(creation: GroupCreationPolicy = .closed) -> GroupHostAdapters {
        GroupHostAdapters(
            freshAuth: RefusingFreshAuthVerifier(),
            recipients: NoRecipientDirectory(),
            custody: SoftwareTestKeyCustody(vault: identityVault, durable: true, acknowledging: .exportableTestKey),
            nodeAnchor: FileGroupNodeAnchorStore(directory: FileManager.default.temporaryDirectory),
            ledgerAnchoring: .sameNode(acknowledging: .pinOnSameDisk),
            creation: creation,
            delivery: HolderFetchOnly())
    }

    private func fixtureDefinition() async throws -> GroupDefinition {
        try makeDefinition(try await makeParties())
    }

    private func changed(
        _ definition: GroupDefinition, _ change: (inout GroupDefinition.Draft) throws -> Void
    ) throws -> GroupDefinition {
        var draft = definition.draft
        try change(&draft)
        return try GroupDefinition(validating: draft)
    }

    private func assertRefused(
        _ expected: GroupTableRefusal, file: StaticString = #filePath, line: UInt = #line,
        _ body: () throws -> Void
    ) {
        XCTAssertThrowsError(try body(), file: file, line: line) { error in
            XCTAssertEqual(error as? GroupTableRefusal, expected, file: file, line: line)
        }
    }

    /// Registers the fixture group, then offers `second` and expects it
    /// refused with the table left as it was.
    private func assertSecondRefused(
        _ expected: GroupTableRefusal, file: StaticString = #filePath, line: UInt = #line,
        _ second: (GroupDefinition) async throws -> GroupDefinition
    ) async throws {
        let host = try table.attachHost()
        let first = try await fixtureDefinition()
        try table.register(first, adapters: adapters(), by: host)
        let offered = try await second(first)
        XCTAssertNotEqual(offered.anchor, first.anchor, file: file, line: line)
        assertRefused(expected, file: file, line: line) {
            try self.table.register(offered, adapters: self.adapters(), by: host)
        }
        XCTAssertEqual(table.anchors, [first.anchor], file: file, line: line)
        XCTAssertNil(table.entry(for: offered.anchor), file: file, line: line)
        XCTAssertEqual(table.protectedCellNames, first.names.foldedNames, file: file, line: line)
    }

    // MARK: One host per resolver

    func testASecondHostOnOneResolverIsRefused() throws {
        XCTAssertFalse(table.hasHost)
        _ = try table.attachHost()
        XCTAssertTrue(table.hasHost)
        assertRefused(.hostAlreadyAttached) { _ = try self.table.attachHost() }
        XCTAssertEqual(GroupTableRefusal.hostAlreadyAttached.refusal, .hostAlreadyAttached)
        XCTAssertEqual(GroupTableRefusal.hostAlreadyAttached.rawValue, "host_already_attached")
    }

    func testAResolverThatHasHadAHostDoesNotGetAnother() throws {
        // The first host is gone; the resolver still has had one.
        do {
            _ = try table.attachHost()
        }
        assertRefused(.hostAlreadyAttached) { _ = try self.table.attachHost() }
    }

    func testOfManyHostsAttachingAtOnceExactlyOneIsAttached() async throws {
        let table = self.table
        let attached = await withTaskGroup(of: Bool.self) { group -> Int in
            for _ in 0..<32 {
                group.addTask { (try? table.attachHost()) != nil }
            }
            var count = 0
            for await made in group where made { count += 1 }
            return count
        }
        XCTAssertEqual(attached, 1)
    }

    func testOnlyTheAttachedHostWritesToTheTable() async throws {
        let definition = try await fixtureDefinition()
        let other = CellResolver.makeIsolatedForTesting()
        let foreign = try other.groupTable.attachHost()

        // Before any host is attached here, and with another resolver's host.
        assertRefused(.notTheAttachedHost) {
            try self.table.register(definition, adapters: self.adapters(), by: foreign)
        }
        let host = try table.attachHost()
        assertRefused(.notTheAttachedHost) {
            try self.table.register(definition, adapters: self.adapters(), by: foreign)
        }
        assertRefused(.notTheAttachedHost) {
            try self.table.protect(definition.names, for: definition.anchor, by: foreign)
        }
        XCTAssertEqual(table.anchors, [])
        XCTAssertEqual(table.protectedCellNames, [])

        try table.register(definition, adapters: adapters(), by: host)
        assertRefused(.notTheAttachedHost) {
            try self.table.update(definition.anchor, by: foreign) { $0.refusal = .restoreFailed }
        }
        XCTAssertNil(table.entry(for: definition.anchor)?.state.refusal)
        XCTAssertEqual(GroupTableRefusal.notTheAttachedHost.refusal, .hostAlreadyAttached)
    }

    func testEachResolverHasItsOwnTable() async throws {
        let definition = try await fixtureDefinition()
        let other = CellResolver.makeIsolatedForTesting()
        XCTAssertFalse(table === other.groupTable)
        let host = try table.attachHost()
        try table.register(definition, adapters: adapters(), by: host)

        XCTAssertNotNil(table.entry(for: definition.anchor))
        XCTAssertNil(other.groupTable.entry(for: definition.anchor))
        XCTAssertFalse(other.groupTable.hasHost)
        // The same group can be hosted by another resolver's own host.
        let otherHost = try other.groupTable.attachHost()
        try other.groupTable.register(definition, adapters: adapters(), by: otherHost)
        try other.groupTable.update(definition.anchor, by: otherHost) { $0.refusal = .storageMissing }
        XCTAssertNil(table.entry(for: definition.anchor)?.state.refusal)
    }

    // MARK: Filed under the owner key

    func testACellFindsItsGroupByItsOwnersSigningKey() async throws {
        let parties = try await makeParties()
        let definition = try makeDefinition(parties)
        let second = try await makeOtherDefinition()
        let host = try table.attachHost()
        try table.register(definition, adapters: adapters(), by: host)
        try table.register(second, adapters: adapters(), by: host)

        let fingerprint = try XCTUnwrap(parties.cellOwner.signingPublicKeyFingerprint)
        let entry = try XCTUnwrap(table.entry(forOwnerKeyFingerprint: fingerprint))
        XCTAssertEqual(entry.definition, definition)
        XCTAssertEqual(entry.anchor, definition.anchor)
        XCTAssertEqual(entry.ownerKeyFingerprint, fingerprint)
        XCTAssertEqual(entry.state, GroupTableEntry.State())
        XCTAssertEqual(table.anchors, [definition.anchor, second.anchor])

        // The custodian's key and a founder's key file nothing.
        for other in [parties.custodian, parties.founders[0]] {
            let key = try XCTUnwrap(other.signingPublicKeyFingerprint)
            XCTAssertNil(table.entry(forOwnerKeyFingerprint: key))
        }
        XCTAssertNil(table.entry(forOwnerKeyFingerprint: ""))
        XCTAssertNil(table.entry(forOwnerKeyFingerprint: FixtureGroup.anchorID))
    }

    func testTheFirstRegistrationOfAGroupStaysWithItsAdapters() async throws {
        let definition = try await fixtureDefinition()
        let host = try table.attachHost()
        let first = try table.register(definition, adapters: adapters(creation: .closed), by: host)
        guard case .registered = first else { return XCTFail("not registered") }
        try table.update(definition.anchor, by: host) { $0.groupCellUUID = "group-cell" }

        // The same group again, as boot does, with other adapters.
        let again = try table.register(
            definition, adapters: adapters(creation: .nodeOwnerApproval(maxGroupsPerCreator: 9)), by: host)
        guard case .kept(let kept) = again else { return XCTFail("registered twice") }
        XCTAssertEqual(kept.adapters.creation, .closed)
        XCTAssertEqual(kept.state.groupCellUUID, "group-cell")
        XCTAssertEqual(table.entry(for: definition.anchor)?.adapters.creation, .closed)
        XCTAssertEqual(table.anchors, [definition.anchor])

        // What the definition hash leaves out may differ and is still the group.
        let otherRoles = try changed(definition) { $0.initialRoles = .open }
        guard case .kept(let stillFirst) = try table.register(otherRoles, adapters: adapters(), by: host) else {
            return XCTFail("registered twice")
        }
        XCTAssertEqual(stillFirst.definition, definition)
    }

    func testOfManyRegistrationsOfOneGroupAtOnceOneRegisters() async throws {
        let definition = try await fixtureDefinition()
        let table = self.table
        let host = try table.attachHost()
        let offered = adapters()
        let registered = await withTaskGroup(of: Bool?.self) { group -> [Bool?] in
            for _ in 0..<32 {
                group.addTask {
                    guard let result = try? table.register(definition, adapters: offered, by: host) else { return nil }
                    if case .registered = result { return true }
                    return false
                }
            }
            var results: [Bool?] = []
            for await result in group { results.append(result) }
            return results
        }
        XCTAssertEqual(registered.filter { $0 == true }.count, 1)
        XCTAssertEqual(registered.filter { $0 == false }.count, 31)
        XCTAssertEqual(table.anchors, [definition.anchor])
    }

    // MARK: What two groups may not share

    func testTheSameAnchorWithAnotherDefinitionIsRefused() async throws {
        let host = try table.attachHost()
        let first = try await fixtureDefinition()
        try table.register(first, adapters: adapters(), by: host)

        let renamed = try changed(first) { $0.displayName = "Another name" }
        let otherFounder = try descriptor(try await identity("founder:someone-else"))
        let refounded = try changed(first) { $0.founders = [otherFounder] }
        let otherCustodian = try descriptor(try await identity("another-custodian"))
        let rekeyed = try changed(first) { $0.custodianKey = otherCustodian }
        let otherOwner = try descriptor(try await identity("another-owner"))
        let reowned = try changed(first) { $0.cellOwnerKey = otherOwner }
        for offered in [renamed, refounded, rekeyed, reowned] {
            assertRefused(.definitionConflict) {
                try self.table.register(offered, adapters: self.adapters(), by: host)
            }
            XCTAssertEqual(table.entry(for: first.anchor)?.definition, first)
        }
        // The key the swapped-in owner holds files nothing.
        XCTAssertNil(table.entry(forOwnerKeyFingerprint: try XCTUnwrap(GroupKeyMaterial.fingerprint(of: otherOwner))))
        XCTAssertEqual(GroupTableRefusal.definitionConflict.refusal, .definitionConflict)
    }

    func testAGroupWithAnotherGroupsCellNameIsRefused() async throws {
        // The group cell's name, in another case, as the other group's vault.
        try await assertSecondRefused(.duplicateCellName) { _ in
            let other = try await self.makeOtherDefinition()
            return try self.changed(other) {
                $0.names = try GroupNames(validatingGroup: "OtherGroupCell", vault: FixtureGroup.cellName.uppercased())
            }
        }
    }

    func testAGroupWithAnotherGroupsOwnerKeyIsRefused() async throws {
        try await assertSecondRefused(.duplicateGroupKey) { first in
            let other = try await self.makeOtherDefinition()
            return try self.changed(other) { $0.cellOwnerKey = first.cellOwnerKey }
        }
    }

    func testAGroupWithAnotherGroupsCustodianKeyIsRefused() async throws {
        try await assertSecondRefused(.duplicateGroupKey) { first in
            let other = try await self.makeOtherDefinition()
            return try self.changed(other) { $0.custodianKey = first.custodianKey }
        }
    }

    func testAGroupOwnedByAnotherGroupsCustodianIsRefused() async throws {
        try await assertSecondRefused(.duplicateGroupKey) { first in
            let other = try await self.makeOtherDefinition()
            return try self.changed(other) { $0.cellOwnerKey = first.custodianKey }
        }
    }

    func testAGroupFoundedByAnotherGroupsIdentityIsRefused() async throws {
        try await assertSecondRefused(.founderIsGroupIdentity) { first in
            let other = try await self.makeOtherDefinition()
            return try self.changed(other) { $0.founders = [first.cellOwnerKey] }
        }
    }

    func testAGroupWhoseNameFoldsToAnotherGroupsIsRefused() async throws {
        try await assertSecondRefused(.displayNameTaken) { first in
            try await self.makeOtherDefinition(displayName: first.displayName.uppercased())
        }
        XCTAssertEqual(GroupTableRefusal.displayNameTaken.refusal, .displayNameTaken)
    }

    func testTwoGroupsThatShareNothingAreBothRegistered() async throws {
        let host = try table.attachHost()
        let first = try await fixtureDefinition()
        let second = try await makeOtherDefinition()
        try table.register(first, adapters: adapters(), by: host)
        try table.register(second, adapters: adapters(), by: host)
        XCTAssertEqual(table.anchors, [first.anchor, second.anchor])
        XCTAssertEqual(table.protectedCellNames, first.names.foldedNames.union(second.names.foldedNames))
        XCTAssertTrue(table.holdsCellName(FixtureGroup.cellName))
        XCTAssertTrue(table.holdsCellName(FixtureGroup.vaultCellName.uppercased()))
        XCTAssertFalse(table.holdsCellName("SomethingElse"))
    }

    // MARK: Names and anchors held without a registration

    func testANameHeldForAnotherAnchorIsNotGivenToAGroup() async throws {
        let host = try table.attachHost()
        let first = try await fixtureDefinition()
        let recorded = try GroupAnchor(slug: "recorded-not-served")
        // A group the ledger records and the host does not serve holds the
        // fixture group's cell name.
        try table.protect(
            try GroupNames(validatingGroup: FixtureGroup.cellName.lowercased(), vault: "RecordedVault"),
            for: recorded, by: host)
        assertRefused(.duplicateCellName) {
            try self.table.register(first, adapters: self.adapters(), by: host)
        }
        XCTAssertEqual(table.anchors, [])
        XCTAssertTrue(table.holdsCellName("recordedvault"))

        // And the other way: a registered group's name is not held for another.
        let second = try await makeOtherDefinition()
        try table.register(second, adapters: adapters(), by: host)
        assertRefused(.duplicateCellName) {
            try self.table.protect(second.names, for: recorded, by: host)
        }
    }

    func testNamesHeldForAnAnchorDoNotKeepThatAnchorOut() async throws {
        let host = try table.attachHost()
        let first = try await fixtureDefinition()
        try table.protect(first.names, for: first.anchor, by: host)
        XCTAssertEqual(table.anchors, [])
        try table.register(first, adapters: adapters(), by: host)
        XCTAssertEqual(table.anchors, [first.anchor])
    }

    func testARetiredAnchorIsNeverRegistered() async throws {
        let host = try table.attachHost()
        let first = try await fixtureDefinition()
        try table.protect(first.names, for: first.anchor, retiring: true, by: host)
        assertRefused(.anchorRetired) {
            try self.table.register(first, adapters: self.adapters(), by: host)
        }
        XCTAssertNil(table.entry(for: first.anchor))
        // Its names stay held.
        XCTAssertTrue(table.holdsCellName(FixtureGroup.cellName))
        XCTAssertEqual(GroupTableRefusal.anchorRetired.refusal, .definitionConflict)

        // A group that is registered is not retired from under its cells.
        let second = try await makeOtherDefinition()
        try table.register(second, adapters: adapters(), by: host)
        assertRefused(.definitionConflict) {
            try self.table.protect(second.names, for: second.anchor, retiring: true, by: host)
        }
        XCTAssertNotNil(table.entry(for: second.anchor))
    }

    // MARK: What the host may change

    func testACellOnceSetStays() async throws {
        let host = try table.attachHost()
        let first = try await fixtureDefinition()
        let second = try await makeOtherDefinition()
        try table.register(first, adapters: adapters(), by: host)
        try table.register(second, adapters: adapters(), by: host)

        let entry = try table.update(first.anchor, by: host) {
            $0.groupCellUUID = "group-cell-1"
            $0.vaultCellUUID = "vault-cell-1"
        }
        XCTAssertEqual(entry.state.groupCellUUID, "group-cell-1")
        // Setting the same cells again is not a change.
        try table.update(first.anchor, by: host) {
            $0.groupCellUUID = "group-cell-1"
            $0.vaultCellUUID = "vault-cell-1"
        }

        assertRefused(.vaultCellFixed) {
            try self.table.update(first.anchor, by: host) { $0.vaultCellUUID = "vault-cell-2" }
        }
        assertRefused(.vaultCellFixed) {
            try self.table.update(first.anchor, by: host) { $0.vaultCellUUID = nil }
        }
        assertRefused(.groupCellFixed) {
            try self.table.update(first.anchor, by: host) { $0.groupCellUUID = "group-cell-2" }
        }
        XCTAssertEqual(GroupTableRefusal.vaultCellFixed.refusal, .vaultBindingMismatch)
        XCTAssertEqual(GroupTableRefusal.groupCellFixed.refusal, .groupBindingMismatch)

        // One group's cell is not another group's, and not both of one's.
        for taken in ["group-cell-1", "vault-cell-1"] {
            assertRefused(.cellTaken) {
                try self.table.update(second.anchor, by: host) { $0.vaultCellUUID = taken }
            }
            assertRefused(.cellTaken) {
                try self.table.update(second.anchor, by: host) { $0.groupCellUUID = taken }
            }
        }
        assertRefused(.cellTaken) {
            try self.table.update(second.anchor, by: host) {
                $0.groupCellUUID = "same-cell"
                $0.vaultCellUUID = "same-cell"
            }
        }
        assertRefused(.cellTaken) {
            try self.table.update(second.anchor, by: host) { $0.groupCellUUID = "" }
        }
        // A refused change changes nothing, the refusal set beside it included.
        assertRefused(.vaultCellFixed) {
            try self.table.update(first.anchor, by: host) {
                $0.vaultCellUUID = "vault-cell-2"
                $0.refusal = .restoreFailed
            }
        }
        XCTAssertEqual(table.entry(for: first.anchor)?.state, GroupTableEntry.State(
            groupCellUUID: "group-cell-1", vaultCellUUID: "vault-cell-1"))
        XCTAssertEqual(table.entry(for: second.anchor)?.state, GroupTableEntry.State())
    }

    func testOneGroupsRefusalAndStopAreItsOwn() async throws {
        let host = try table.attachHost()
        let first = try await fixtureDefinition()
        let second = try await makeOtherDefinition()
        try table.register(first, adapters: adapters(), by: host)
        try table.register(second, adapters: adapters(), by: host)

        try table.update(first.anchor, by: host) {
            $0.refusal = .storageMissing
            $0.stop = GroupTableStop(reason: "stopped by the operator", at: FixtureGroup.sealedAt)
        }
        XCTAssertEqual(table.entry(for: first.anchor)?.state.refusal, .storageMissing)
        XCTAssertNotNil(table.entry(for: first.anchor)?.state.stop)
        XCTAssertNil(table.entry(for: second.anchor)?.state.refusal)
        XCTAssertNil(table.entry(for: second.anchor)?.state.stop)

        // A refusal clears when the host clears it.
        try table.update(first.anchor, by: host) { $0.refusal = nil }
        XCTAssertNil(table.entry(for: first.anchor)?.state.refusal)
        XCTAssertNotNil(table.entry(for: first.anchor)?.state.stop)
    }

    func testAGroupThatIsNotRegisteredCannotBeChanged() async throws {
        let host = try table.attachHost()
        let unknown = try GroupAnchor(slug: "never-registered")
        assertRefused(.notRegistered) {
            try self.table.update(unknown, by: host) { $0.refusal = nil }
        }
        XCTAssertEqual(GroupTableRefusal.notRegistered.refusal, .notRegistered)
        XCTAssertNil(table.entry(for: unknown))
    }

    // MARK: Codes

    func testEveryTableRefusalHasAFixedCodeAndAGroupRefusal() {
        let expected: [GroupTableRefusal: (String, GroupEntityRefusal)] = [
            .hostAlreadyAttached: ("host_already_attached", .hostAlreadyAttached),
            .notTheAttachedHost: ("not_the_attached_host", .hostAlreadyAttached),
            .definitionConflict: ("definition_conflict", .definitionConflict),
            .duplicateCellName: ("duplicate_cell_name", .definitionConflict),
            .duplicateGroupKey: ("duplicate_group_key", .definitionConflict),
            .founderIsGroupIdentity: ("founder_is_group_identity", .definitionConflict),
            .displayNameTaken: ("display_name_taken", .displayNameTaken),
            .ownerKeyUnusable: ("owner_key_unusable", .definitionConflict),
            .anchorRetired: ("anchor_retired", .definitionConflict),
            .notRegistered: ("not_registered", .notRegistered),
            .cellTaken: ("cell_taken", .groupBindingMismatch),
            .groupCellFixed: ("group_cell_fixed", .groupBindingMismatch),
            .vaultCellFixed: ("vault_cell_fixed", .vaultBindingMismatch),
            .membershipCellFixed: ("membership_cell_fixed", .groupBindingMismatch),
        ]
        XCTAssertEqual(Set(expected.keys), Set(GroupTableRefusal.allCases))
        for (refusal, (code, group)) in expected {
            XCTAssertEqual(refusal.rawValue, code)
            XCTAssertEqual(refusal.refusal, group, code)
        }
        XCTAssertEqual(GroupTableRefusal(GroupDefinitionConflict.anchor), .definitionConflict)
        XCTAssertEqual(GroupTableRefusal(GroupDefinitionConflict.cellName), .duplicateCellName)
        XCTAssertEqual(GroupTableRefusal(GroupDefinitionConflict.groupKey), .duplicateGroupKey)
        XCTAssertEqual(GroupTableRefusal(GroupDefinitionConflict.founderIsGroupIdentity), .founderIsGroupIdentity)
        XCTAssertEqual(GroupTableRefusal(GroupDefinitionConflict.displayName), .displayNameTaken)
    }

    // MARK: Tests start clean

    func testTheResolversTestResetEmptiesTheTable() async throws {
        let host = try table.attachHost()
        let first = try await fixtureDefinition()
        try table.register(first, adapters: adapters(), by: host)
        try table.protect(
            try GroupNames(validatingGroup: "HeldGroup", vault: "HeldVault"),
            for: try GroupAnchor(slug: "held-anchor"), retiring: true, by: host)

        await resolver.resetRuntimeStateForTesting()
        XCTAssertFalse(table.hasHost)
        XCTAssertEqual(table.anchors, [])
        XCTAssertEqual(table.protectedCellNames, [])
        XCTAssertNil(table.entry(for: first.anchor))
        // The host from before the reset is no longer this table's host.
        assertRefused(.notTheAttachedHost) {
            try self.table.register(first, adapters: self.adapters(), by: host)
        }
        let next = try table.attachHost()
        try table.register(first, adapters: adapters(), by: next)
    }
}
