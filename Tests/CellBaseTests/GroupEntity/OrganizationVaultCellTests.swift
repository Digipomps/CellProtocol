// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
import CellBaseTestSupport
@_spi(Testing) @testable import CellBase

// The vault cell creates a group only from the seal its definition derives
// and only inside the dated window, starts refused with a fixed code on
// anything else, and never writes during start.

final class OrganizationVaultCellTests: GroupVaultCellTestCase {

    // MARK: Genesis

    func testGenesisOnlyWithTheSealTheDefinitionExpectsAndOnlyWhileTheWindowIsOpen() async throws {
        let parties = try await makeParties()
        let owner = parties.cellOwner
        let founder = try XCTUnwrap(parties.founders.first)
        let definition = try makeDefinition(parties)
        let cell = try await startFresh(definition)

        // Empty storage inside the window waits for the founders.
        var state = try await vaultState(cell, as: owner)
        XCTAssertEqual(state[Field.phase], .string("awaitingGenesis"))
        XCTAssertEqual(state[Field.refusal], .null)
        XCTAssertEqual(state[Field.stopped], .bool(false))
        XCTAssertEqual(state[Field.genesisOpen], .bool(true))
        XCTAssertEqual(state[Field.keyIsExportable], .bool(true))
        XCTAssertEqual(state[Field.sealHash], .string(try definition.expectedSealHash().base64EncodedString()))
        XCTAssertEqual(state[Field.testHost], .bool(true))
        XCTAssertNil(state[Field.journalCount])
        let cellOwner = try await cell.getOwner(requester: owner)
        XCTAssertEqual(cellOwner.uuid, owner.uuid)
        XCTAssertNotEqual(cellOwner.uuid, parties.custodian.uuid)

        let good = try await sealJSON(definition, signedBy: parties.founders)

        // Only the cell owner's own proof opens the key. The founder holds a
        // perfectly good seal and is still not let in.
        do {
            _ = try await cell.set(keypath: OrganizationVaultCellContract.genesis, value: genesisPayload(good), requester: founder)
            XCTFail("a founder created the group directly in the vault cell")
        } catch CellAuthorizationError.denied(let decision) {
            XCTAssertFalse(decision.allowed)
        }
        await assertDenied("state read by a founder") {
            try await cell.get(keypath: OrganizationVaultCellContract.state, requester: founder)
        }

        // Payloads that are not the expected seal, signed by every founder.
        await assertGenesisRefused(cell, .object([:]), as: owner, .invalidPayload("seal_missing"))
        await assertGenesisRefused(cell, .object([OrganizationVaultCell.sealJSONField: .string(good.base64EncodedString())]),
                                   as: owner, .invalidPayload("seal_missing"))
        await assertGenesisRefused(cell, genesisPayload(Data("{".utf8)), as: owner, .invalidPayload("seal_undecodable"))
        let unsigned = try JSONEncoder().encode(try definition.unsignedSeal())
        await assertGenesisRefused(cell, genesisPayload(unsigned), as: owner, .invalidPayload("seal_signatures_invalid"))

        // A seal for another group: same founder, same custodian key, validly
        // signed, but not what this definition derives.
        let otherDefinition = try makeDefinition(parties) { $0.displayName = "En annen gruppe" }
        let other = try await sealJSON(otherDefinition, signedBy: parties.founders)
        await assertGenesisRefused(cell, genesisPayload(other), as: owner, .invalidPayload("seal_not_expected"))

        // A seal with the expected hash whose signature is by someone else.
        let stranger = try await identity("stranger")
        var forged = try definition.unsignedSeal()
        let strangerSignature = try await stranger.sign(data: try forged.canonicalPayloadData())
        forged.signatures = [OrganizationFounderSignature(
            founder: try descriptor(founder),
            signedAt: FixtureGroup.sealedAt,
            signature: try XCTUnwrap(strangerSignature)
        )]
        await assertGenesisRefused(cell, genesisPayload(try JSONEncoder().encode(forged)), as: owner,
                                   .invalidPayload("seal_signatures_invalid"))

        await assertPhase(cell, .awaitingGenesis)
        XCTAssertNil(cell.persistedSnapshotData, "a refused genesis stores nothing")
        var storedData = try await storedSnapshotData(uuid: cell.uuid)
        XCTAssertNil(storedData)

        // After the window the same good seal is refused: empty storage is no
        // longer a new group, with no configuration change.
        clock.now = FixtureGroup.afterGenesis
        await assertGenesisRefused(cell, genesisPayload(good), as: owner, .notReady(.snapshotMissing))
        state = try await vaultState(cell, as: owner)
        assertRefused(state, .snapshotMissing)
        XCTAssertNil(cell.persistedSnapshotData)

        // Inside the window the expected seal creates the group.
        clock.now = FixtureGroup.duringGenesis
        let created = try await createGroup(in: cell, definition: definition, parties: parties)
        XCTAssertEqual(created[Field.phase], .string("ready"))
        state = try await vaultState(cell, as: owner)
        XCTAssertEqual(try canonicalJSON(ValueType.object(state)), try canonicalJSON(ValueType.object(created)))
        let issuerDID = try IdentityLinkProtocolService.did(for: definition.custodianKey)
        XCTAssertEqual(state[Field.phase], .string("ready"))
        XCTAssertEqual(state[Field.refusal], .null)
        XCTAssertEqual(state[Field.stopped], .bool(false))
        XCTAssertEqual(state[Field.sealHash], .string(try definition.expectedSealHash().base64EncodedString()))
        XCTAssertEqual(state[Field.policyVersion], .integer(1))
        XCTAssertEqual(state[Field.policyHash], .string(try definition.initialPolicy().policyHash().base64EncodedString()))
        XCTAssertEqual(state[Field.statusSequence], .integer(1))
        XCTAssertEqual(state[Field.journalCount], .integer(1))
        XCTAssertEqual(state[Field.issuedCount], .integer(0))
        XCTAssertEqual(state[Field.keyIsExportable], .bool(true))
        XCTAssertEqual(state[Field.issuerDID], .string(issuerDID))
        XCTAssertEqual(state[Field.credentialType], .string(definition.credentialType))
        XCTAssertEqual(state[Field.genesisOpen], .bool(true))
        XCTAssertEqual(state[Field.testHost], .bool(true))
        XCTAssertEqual(state.count, 14, "the thirteen fields of a ready vault, and the mark of a test host")

        // The node mirrors the first status list straight away.
        let mirrored = await CredentialStatusRegistry.shared.hasMirror(issuerDID: issuerDID)
        XCTAssertTrue(mirrored)

        // What storage holds is the vault's snapshot as raw bytes.
        storedData = try await storedSnapshotData(uuid: cell.uuid)
        let stored = try XCTUnwrap(storedData)
        XCTAssertEqual(stored, cell.persistedSnapshotData)
        let snapshot = try JSONDecoder().decode(OrganizationVaultSnapshot.self, from: stored)
        XCTAssertEqual(snapshot.journal.count, 1)
        XCTAssertEqual(try snapshot.seal.sealHash(), try definition.expectedSealHash())
        XCTAssertEqual(snapshot.seal.signatures.map(\.founder), definition.founders)
        // And the cell's file now names its group.
        XCTAssertEqual(cell.storedGroupAnchorID, definition.anchor.id)
        let storedCell = try await storedVaultCell(uuid: cell.uuid)
        XCTAssertEqual(storedCell.storedGroupAnchorID, definition.anchor.id)

        // A group is created once.
        await assertGenesisRefused(cell, genesisPayload(good), as: owner, .notReady(nil))
        XCTAssertEqual(cell.persistedSnapshotData, stored)
    }

    func testGenesisNeedsEveryFoundersSignature() async throws {
        let parties = try await makeParties(founderNames: ["kjetil", "petter"])
        let owner = parties.cellOwner
        let definition = try makeDefinition(parties)
        let cell = try await startFresh(definition)

        let one = try await sealJSON(definition, signedBy: [parties.founders[0]])
        await assertGenesisRefused(cell, genesisPayload(one), as: owner, .invalidPayload("seal_signatures_invalid"))
        await assertPhase(cell, .awaitingGenesis)

        let state = try await createGroup(in: cell, definition: definition, parties: parties)
        XCTAssertEqual(state[Field.phase], .string("ready"))
        let stored = try XCTUnwrap(cell.persistedSnapshotData)
        let snapshot = try JSONDecoder().decode(OrganizationVaultSnapshot.self, from: stored)
        XCTAssertEqual(snapshot.journal.first?.approverUUIDs, parties.founders.map(\.uuid).sorted())
        XCTAssertEqual(snapshot.initialPolicy.owners, definition.founders)
    }

    /// Verified persist: a write storage refused, and a write storage took
    /// and lost, are both noticed. Nothing is created, and the same seal
    /// works once storage does.
    func testGenesisThatCannotBeStoredCreatesNothing() async throws {
        let parties = try await makeParties()
        let owner = parties.cellOwner
        let definition = try makeDefinition(parties)
        let cell = try await startFresh(definition)
        let good = try await sealJSON(definition, signedBy: parties.founders)
        let issuerDID = try IdentityLinkProtocolService.did(for: definition.custodianKey)

        // Storage refuses the write. What it holds is what it held.
        storage.failWrites = true
        await assertGenesisRefused(cell, genesisPayload(good), as: owner, .persistenceUnavailable)
        await assertPhase(cell, .awaitingGenesis)
        XCTAssertNil(cell.persistedSnapshotData)
        var storedData = try await storedSnapshotData(uuid: cell.uuid)
        XCTAssertNil(storedData)
        storage.failWrites = false

        // Storage reports the write as taken and keeps nothing. Only the
        // read-back can tell.
        front.dropWrites = true
        await assertGenesisRefused(cell, genesisPayload(good), as: owner, .persistenceUnavailable)
        XCTAssertGreaterThan(front.droppedWrites, 0, "the write reached storage and was lost there")
        await assertPhase(cell, .storeFailed, "what storage holds is not known until it is read again")
        XCTAssertNil(cell.persistedSnapshotData)
        storedData = try await storedSnapshotData(uuid: cell.uuid)
        XCTAssertNil(storedData)
        var state = try await vaultState(cell, as: owner)
        XCTAssertEqual(Set(state.keys), Self.refusedFields)
        let mirroredEarly = await CredentialStatusRegistry.shared.hasMirror(issuerDID: issuerDID)
        XCTAssertFalse(mirroredEarly, "a status list that was not stored is not handed to the node")

        front.dropWrites = false
        state = try await createGroup(in: cell, definition: definition, parties: parties)
        XCTAssertEqual(state[Field.phase], .string("ready"))
        storedData = try await storedSnapshotData(uuid: cell.uuid)
        XCTAssertNotNil(storedData)
    }

    /// A custodian that was there and was the expected one at start, but
    /// whose key no longer answers, is found out at genesis. The code the
    /// caller gets is the one `state` shows.
    func testGenesisWithACustodianThatCannotSignIsRefusedWithTheCodeStateShows() async throws {
        let parties = try await makeParties()
        let owner = parties.cellOwner
        let definition = try makeDefinition(parties)
        let cell = try await startFresh(definition)
        await assertPhase(cell, .awaitingGenesis)
        let seal = try await sealJSON(definition, signedBy: parties.founders)

        vault.failSigning(of: parties.custodian)
        await assertGenesisRefused(cell, genesisPayload(seal), as: owner, .notReady(.custodianUnavailable))
        var state = try await vaultState(cell, as: owner)
        assertRefused(state, .custodianUnavailable)
        await assertPhase(cell, .refused(.custodianUnavailable))
        // Asked again, the answer is the same and still the one state shows.
        await assertGenesisRefused(cell, genesisPayload(seal), as: owner, .notReady(.custodianUnavailable))
        XCTAssertNil(cell.persistedSnapshotData, "nothing was created")
        let storedData = try await storedSnapshotData(uuid: cell.uuid)
        XCTAssertNil(storedData)
        let issuerDID = try IdentityLinkProtocolService.did(for: definition.custodianKey)
        let mirrored = await CredentialStatusRegistry.shared.hasMirror(issuerDID: issuerDID)
        XCTAssertFalse(mirrored)

        // While the key does not answer, a new process does not register the
        // group at all.
        try await assertRestartThrows(.custodianUnavailable, definition)

        // Nothing was stored, so with the key back a new start waits for
        // genesis again and the same seal creates the group.
        vault.restoreSigning()
        let restarted = try await restartVault(definition)
        XCTAssertEqual(restarted.uuid, cell.uuid)
        await assertPhase(restarted, .awaitingGenesis)
        state = try await createGroup(in: restarted, definition: definition, parties: parties)
        XCTAssertEqual(state[Field.phase], .string("ready"))
    }

    // MARK: Start sequence

    /// A test host holds software keys and nothing else, so it runs no group
    /// that requires a key that cannot be exported: not a new one, and not
    /// one that exists.
    func testATestHostRunsNoGroupThatRequiresANonExportableKey() async throws {
        let parties = try await makeParties()
        let owner = parties.cellOwner
        let strict = try makeDefinition(parties, keyCustody: .nonExportableRequired)

        clock.now = FixtureGroup.duringGenesis
        try await boot()
        await assertRegistrationThrows(.softwareKeyNotAllowed, strict, plan: .create)
        XCTAssertNil(host.entry(for: strict.anchor))
        XCTAssertEqual(storage.storedUUIDs, [], "no cell was made for it")

        // A definition that says so explicitly is run, and the key is labelled.
        let staging = try makeDefinition(parties, keyCustody: .softwareTestKeyAllowed)
        let allowed = try await startFresh(staging)
        var state = try await vaultState(allowed, as: owner)
        XCTAssertEqual(state[Field.phase], .string("awaitingGenesis"))
        XCTAssertEqual(state[Field.keyIsExportable], .bool(true))

        // An existing group does not start either when its definition stops
        // allowing the software key.
        try await createGroup(in: allowed, definition: staging, parties: parties)
        let stored = allowed.persistedSnapshotData
        XCTAssertEqual(try strict.expectedSealHash(), try staging.expectedSealHash())
        try await assertRestartThrows(.softwareKeyNotAllowed, strict)
        let storedData = try await storedSnapshotData(uuid: allowed.uuid)
        XCTAssertEqual(storedData, stored)

        // The definition that allows it still restores the group.
        let restarted = try await restartVault(staging)
        state = try await vaultState(restarted, as: owner)
        XCTAssertEqual(state[Field.phase], .string("ready"))

        // The rule is the test host's own: custody that says its keys
        // cannot be exported does not get such a group past it.
        custodySealedCalls = 100
        try await assertRestartThrows(.softwareKeyNotAllowed, strict)
        custodySealedCalls = 0
    }

    /// A group that requires a key that cannot be exported, on a host made
    /// the production way, with a key store that said so when the host
    /// asked and turns out to hold a software key when the cell starts: the
    /// vault is refused, and the reader is told the key is a software key.
    func testAKeyThatTurnsOutToBeASoftwareKeyIsRefusedAndLabelled() async throws {
        let parties = try await makeParties()
        let owner = parties.cellOwner
        let strict = try makeDefinition(parties, keyCustody: .nonExportableRequired)
        let seal = try await sealJSON(strict, signedBy: parties.founders)

        let bare = makeResolver(on: storage)
        let custody = GroupTestCustody(vault: vault)
        custody.claimNonExportable(forCalls: 1)
        let production = try await GroupEntityHost(
            resolver: bare, identityVault: vault, nodeOwner: nodeOwner, adapters: makeAdapters(custody: custody))
        let registration = try await production.registerVault(strict, plan: .create)
        let cell = try XCTUnwrap(registration.cell)
        XCTAssertEqual(custody.custodianCalls, 1, "the host's lookup was answered; the cell's was refused before it")

        let state = try await vaultState(cell, as: owner)
        XCTAssertEqual(state[Field.phase], .string("refused"))
        XCTAssertEqual(state[Field.refusal], .string(GroupEntityRefusal.softwareKeyNotAllowed.rawValue))
        XCTAssertEqual(state[Field.keyIsExportable], .bool(true), "the reader is told the key is a software key")
        XCTAssertEqual(Set(state.keys), Field.refusedFields)
        await assertGenesisRefused(cell, genesisPayload(seal), as: owner, .notReady(.softwareKeyNotAllowed))
        XCTAssertNil(cell.persistedSnapshotData)
    }

    func testStartSequenceRefusesWithAFixedCodeBeforeAnySnapshotIsRead() async throws {
        let parties = try await makeParties()
        let owner = parties.cellOwner
        let definition = try makeDefinition(parties)

        // No group registered for the cell.
        clock.now = FixtureGroup.duringGenesis
        try await boot()
        var cell = try await unregisteredVaultCell(owner: owner, on: resolver)
        var state = try await vaultState(cell, as: owner)
        assertRefused(state, .notRegistered)
        XCTAssertEqual(state[Field.keyIsExportable], .null, "nothing is known about the key yet")
        await assertGenesisRefused(cell, .object([:]), as: owner, .notReady(.notRegistered))

        // The host could not read the storage of a recorded cell.
        _ = try await startFresh(definition)
        storage.isUnavailable = true
        clock.now = FixtureGroup.duringGenesis
        try await boot()
        var registration = try await host.registerVault(definition, plan: .restore(uuid: try XCTUnwrap(vaultUUID), genesisRecorded: false))
        XCTAssertEqual(registration.refusal, .cellStorageUnavailable)
        XCTAssertNil(registration.cell)
        XCTAssertEqual(host.entry(for: definition.anchor)?.state.refusal, .cellStorageUnavailable)
        var known = await resolver.resolveOwnerPolicy(named: definition.names.vault)
        XCTAssertNil(known, "a name with no restored cell gets no resolve, so nobody is given an empty one")
        storage.isUnavailable = false

        // The recorded cell is not in storage at all.
        XCTAssertTrue(storage.remove(uuid: try XCTUnwrap(vaultUUID)))
        try await boot()
        registration = try await host.registerVault(definition, plan: .restore(uuid: try XCTUnwrap(vaultUUID), genesisRecorded: false))
        XCTAssertEqual(registration.refusal, .storageMissing, "inside the genesis window too")
        XCTAssertNil(registration.cell)
        known = await resolver.resolveOwnerPolicy(named: definition.names.vault)
        XCTAssertNil(known)
        XCTAssertEqual(storage.storedUUIDs, [], "a missing cell is not replaced by a new one")

        // The definition names another cell owner than the identity vault holds.
        let elsewhere = try await identity("somewhere-else")
        let otherOwner = try makeDefinition(parties) { $0.cellOwnerKey = try self.descriptor(elsewhere) }
        try await boot()
        await assertRegistrationThrows(.cellOwnerNotExpected, otherOwner, plan: .create)

        // The identity vault holds another custodian key than the definition names.
        let otherCustodian = try makeDefinition(parties) { $0.custodianKey = try self.descriptor(elsewhere) }
        await assertRegistrationThrows(.custodianKeyNotExpected, otherCustodian, plan: .create)
        XCTAssertEqual(storage.storedUUIDs, [])

        // The same two found by the cell itself, when custody changes its
        // answer between the host's check and the cell's start.
        for (error, code) in [(GroupKeyCustodyError.keyNotExpected, GroupEntityRefusal.custodianKeyNotExpected),
                              (.unavailable, .custodianUnavailable), (.discarded, .custodianUnavailable)] {
            custodyFailure = (error, 1)
            cell = try await startFresh(definition)
            XCTAssertGreaterThan(custody.custodianCalls, 1, "the cell asked custody itself")
            state = try await vaultState(cell, as: owner)
            assertRefused(state, code)
            XCTAssertEqual(state[Field.keyIsExportable], .null)
        }
        custodyFailure = nil

        // Founders not configured yet, and the window closed: empty storage
        // is refused, not treated as a new group.
        let noFounders = try makeDefinition(parties) { $0.founders = [] }
        cell = try await startFresh(noFounders)
        state = try await vaultState(cell, as: owner)
        assertRefused(state, .snapshotMissing)

        cell = try await startFresh(try makeDefinition(parties, genesisOpenUntil: nil))
        state = try await vaultState(cell, as: owner)
        assertRefused(state, .snapshotMissing)

        cell = try await startFresh(definition, now: FixtureGroup.afterGenesis)
        state = try await vaultState(cell, as: owner)
        assertRefused(state, .snapshotMissing)
        let seal = try await sealJSON(definition, signedBy: parties.founders)
        await assertGenesisRefused(cell, genesisPayload(seal), as: owner, .notReady(.snapshotMissing))
    }

    /// The same rows with a damaged snapshot in storage. Each one answers
    /// before the stored bytes are looked at, so none of them reports what
    /// the bytes are like, and the bytes stay as they were.
    func testStartSequenceRefusesWithItsOwnCodeBeforeADamagedSnapshotIsLookedAt() async throws {
        let parties = try await makeParties()
        let owner = parties.cellOwner
        let definition = try makeDefinition(parties)
        var cell = try await startFresh(definition)
        try await createGroup(in: cell, definition: definition, parties: parties)
        let uuid = cell.uuid
        let seal = try await sealJSON(definition, signedBy: parties.founders)
        let damaged = Data("not a snapshot".utf8)
        try await rewriteStoredSnapshot(of: cell) { _ in damaged }
        let atRest = try XCTUnwrap(storage.storedBytes(uuid: uuid))

        func assertStartedRefused(
            _ cell: OrganizationVaultCell,
            _ code: GroupEntityRefusal,
            line: UInt = #line
        ) async throws {
            XCTAssertEqual(cell.uuid, uuid, "the stored cell is loaded, not replaced", line: line)
            let state = try await vaultState(cell, as: owner)
            assertRefused(state, code, line: line)
            await assertGenesisRefused(cell, genesisPayload(seal), as: owner, .notReady(code), line: line)
            XCTAssertEqual(cell.persistedSnapshotData, damaged, line: line)
            let storedData = try await storedSnapshotData(uuid: uuid)
            XCTAssertEqual(storedData, damaged, line: line)
        }

        // What the bytes themselves give, once every earlier row passes.
        cell = try await restartVault(definition)
        try await assertStartedRefused(cell, .snapshotUndecodable)

        // No group registered for the cell.
        try await boot()
        cell = try await restoreUnregistered(uuid: uuid, owner: owner, on: resolver)
        try await assertStartedRefused(cell, .notRegistered)

        // The host could not read the storage of the recorded cell.
        storage.isUnavailable = true
        try await boot()
        let registration = try await host.registerVault(definition, plan: .restore(uuid: uuid, genesisRecorded: false))
        XCTAssertEqual(registration.refusal, .cellStorageUnavailable)
        XCTAssertNil(registration.cell)
        storage.isUnavailable = false

        // The definition names another cell owner than the identity vault holds.
        let elsewhere = try await identity("somewhere-else")
        let otherOwner = try makeDefinition(parties) { $0.cellOwnerKey = try self.descriptor(elsewhere) }
        try await assertRestartThrows(.cellOwnerNotExpected, otherOwner)

        // The identity vault holds another custodian key than the definition names.
        let otherCustodian = try makeDefinition(parties) { $0.custodianKey = try self.descriptor(elsewhere) }
        try await assertRestartThrows(.custodianKeyNotExpected, otherCustodian)

        // Custody changes its answer between the host's check and the cell's start.
        custodyFailure = (.keyNotExpected, 1)
        cell = try await restartVault(definition)
        try await assertStartedRefused(cell, .custodianKeyNotExpected)
        custodyFailure = (.unavailable, 1)
        cell = try await restartVault(definition)
        try await assertStartedRefused(cell, .custodianUnavailable)
        custodyFailure = nil

        // The definition does not allow the software key.
        let strict = try makeDefinition(parties, keyCustody: .nonExportableRequired)
        try await assertRestartThrows(.softwareKeyNotAllowed, strict)

        XCTAssertEqual(storage.storedBytes(uuid: uuid), atRest, "none of it wrote to the cell's file")
    }

    func testMissingCustodianOrOwnerIdentityIsRefusedAndNeverCreated() async throws {
        // An identity vault with the cell owner and the founder, but nothing
        // under the custodian context.
        let founder = try await identity("founder:kjetil")
        let owner = try await identity(FixtureGroup.anchor.ownerContext)
        let custodianElsewhere = try await identity("held-somewhere-else")
        linkedOwnerUUIDs.append(owner.uuid)
        let parties = Parties(founders: [founder], custodian: custodianElsewhere, cellOwner: owner)
        let definition = try makeDefinition(parties)

        try await boot()
        await assertRegistrationThrows(.custodianUnavailable, definition, plan: .create)
        let created = await vault.identity(for: FixtureGroup.anchor.custodianContext, makeNewIfNotFound: false)
        XCTAssertNil(created, "nobody creates a group key by asking for it")
        XCTAssertFalse(vault.createdContexts.contains(FixtureGroup.anchor.custodianContext))
        XCTAssertEqual(storage.storedUUIDs, [])
        XCTAssertNil(host.entry(for: definition.anchor))

        // The same for a group whose cell owner the vault does not hold.
        let other = try GroupAnchor(slug: "no-owner-here")
        let ownerElsewhere = try await identity("owner-held-somewhere-else")
        let otherCustodian = try await identity(other.custodianContext)
        let ownerless = try GroupDefinition(validating: GroupDefinition.Draft(
            anchor: other,
            displayName: "No owner here",
            credentialType: "NoOwnerRoleCredential",
            ownershipTemplateID: OwnershipAgreement.oneAlone.templateID,
            ownerRoleID: TestRole.owner.rawValue,
            sealedAt: FixtureGroup.sealedAt,
            timeZoneID: "UTC",
            initialRoles: .open,
            purposePrefix: "purpose://test.no-owner-here.",
            founders: [try descriptor(founder)],
            custodianKey: try descriptor(otherCustodian),
            cellOwnerKey: try descriptor(ownerElsewhere),
            keyCustody: .softwareTestKeyAllowed,
            trust: .pinned(genesisOpenUntil: FixtureGroup.genesisOpenUntil)
        ))
        let before = vault.createdContexts
        await assertRegistrationThrows(.cellOwnerUnavailable, ownerless, plan: .create)
        XCTAssertEqual(vault.createdContexts, before, "registration made no identity")
        let madeOwner = await vault.identity(for: other.ownerContext, makeNewIfNotFound: false)
        XCTAssertNil(madeOwner)
        XCTAssertEqual(storage.storedUUIDs, [])
    }

    func testCellWhoseOwnerCannotSignIsRefused() async throws {
        let parties = try await makeParties()
        let definition = try makeDefinition(parties)

        // A cell outside every resolver has no group.
        let away = EphemeralIdentityVault()
        let made = await away.identity(for: "held-elsewhere", makeNewIfNotFound: true)
        let absent = try XCTUnwrap(made)
        let detached = await OrganizationVaultCell(owner: absent.publicIdentitySnapshot())
        await assertPhase(detached, .refused(.notRegistered))

        // The host does not register a group whose owner key does not answer.
        vault.failSigning(of: parties.cellOwner)
        try await boot()
        await assertRegistrationThrows(.cellOwnerUnavailable, definition, plan: .create)
        vault.restoreSigning()

        // A running cell whose owner key stops answering serves nothing, and
        // serves again when the key is back: the proof is asked at every
        // access.
        let cell = try await startFresh(definition)
        await assertPhase(cell, .awaitingGenesis)
        vault.failSigning(of: parties.cellOwner)
        await assertPhase(cell, .refused(.cellOwnerUnavailable))
        vault.restoreSigning()
        await assertPhase(cell, .awaitingGenesis)
    }

    // MARK: Refused restore

    func testRestoreIsRefusedForWrongSealHashWrongCredentialTypeOrTamperedSnapshot() async throws {
        let parties = try await makeParties()
        let owner = parties.cellOwner
        let definition = try makeDefinition(parties)
        let first = try await startFresh(definition)
        try await createGroup(in: first, definition: definition, parties: parties)
        let good = try XCTUnwrap(first.persistedSnapshotData)
        let uuid = first.uuid
        let seal = try await sealJSON(definition, signedBy: parties.founders)

        // The same definition restores the group, after the window too.
        var cell = try await restartVault(definition, now: FixtureGroup.afterGenesis)
        XCTAssertFalse(cell === first)
        XCTAssertEqual(cell.uuid, uuid)
        var state = try await vaultState(cell, as: owner)
        XCTAssertEqual(state[Field.phase], .string("ready"))
        XCTAssertEqual(state[Field.journalCount], .integer(1))
        XCTAssertEqual(state[Field.statusSequence], .integer(1))
        XCTAssertEqual(state[Field.genesisOpen], .bool(false))
        await assertGenesisRefused(cell, genesisPayload(seal), as: owner, .notReady(nil))

        func assertRefusedRestart(
            _ changed: GroupDefinition,
            _ code: GroupEntityRefusal,
            expectedBytes: Data,
            line: UInt = #line
        ) async throws {
            let cell = try await restartVault(changed)
            XCTAssertEqual(cell.uuid, uuid, "the stored cell is loaded, not replaced", line: line)
            let state = try await vaultState(cell, as: owner)
            assertRefused(state, code, line: line)
            await assertPhase(cell, .refused(code), line: line)
            // Sets refuse with the same code, inside the genesis window too.
            await assertGenesisRefused(cell, genesisPayload(seal), as: owner, .notReady(code), line: line)
            // The stored bytes are what they were.
            XCTAssertEqual(cell.persistedSnapshotData, expectedBytes, line: line)
            let storedData = try await storedSnapshotData(uuid: uuid)
            XCTAssertEqual(storedData, expectedBytes, line: line)
        }

        // The definition describes another group: another expected seal hash.
        let renamed = try makeDefinition(parties) { $0.displayName = "En annen gruppe" }
        try await assertRefusedRestart(renamed, .sealNotExpected, expectedBytes: good)

        let petter = try await identity("founder:petter")
        let otherFounder = try makeDefinition(parties) { $0.founders = [try self.descriptor(petter)] }
        try await assertRefusedRestart(otherFounder, .sealNotExpected, expectedBytes: good)

        // No founders in the definition: there is no seal to expect.
        let noFounders = try makeDefinition(parties) { $0.founders = [] }
        try await assertRefusedRestart(noFounders, .sealNotExpected, expectedBytes: good)

        // The credential type comes from the definition, not from storage.
        let retyped = try makeDefinition(parties) { $0.credentialType = "AnotherRoleCredential" }
        try await assertRefusedRestart(retyped, .credentialTypeNotExpected, expectedBytes: good)

        // Tampered snapshots under the right definition.
        cell = try await restartVault(definition)
        state = try await vaultState(cell, as: owner)
        XCTAssertEqual(state[Field.phase], .string("ready"), "the refusals above changed nothing in storage")

        let tamperings: [(String, GroupEntityRefusal, (inout OrganizationVaultSnapshot) throws -> Void)] = [
            ("journal entry changed", .journalInvalid, { $0.journal[0].payloadSummary = "noe annet" }),
            ("journal signature removed", .journalInvalid, { $0.journalSignatures = [] }),
            ("journal emptied", .journalInvalid, { $0.journal = []; $0.journalSignatures = [] }),
            ("status list removed", .statusListInvalid, { $0.statusList = nil }),
            ("status list changed", .statusListInvalid, { $0.statusList?.revokedCredentialIDs = ["urn:uuid:made-up"] }),
            ("founder signature removed", .policyChainInvalid, { $0.seal.signatures = [] }),
            ("unknown schema", .snapshotSchemaUnsupported, { $0.schema = "haven.organization-vault-snapshot.v0" }),
        ]
        for (name, code, change) in tamperings {
            let bytes = try changedSnapshot(good, change)
            try await rewriteStoredSnapshot(of: cell) { _ in bytes }
            XCTAssertNotEqual(bytes, good, name)
            cell = try await restartVault(definition)
            XCTAssertEqual(cell.uuid, uuid, name)
            state = try await vaultState(cell, as: owner)
            assertRefused(state, code)
            XCTAssertEqual(state[Field.refusal], .string(code.rawValue), name)
            await assertGenesisRefused(cell, genesisPayload(seal), as: owner, .notReady(code))
            let storedData = try await storedSnapshotData(uuid: uuid)
            XCTAssertEqual(storedData, bytes, "\(name): bytes left as found")
        }

        // Putting the good bytes back restores the group: a refusal is not
        // remembered anywhere but in what the storage holds.
        try await rewriteStoredSnapshot(of: cell) { _ in good }
        cell = try await restartVault(definition)
        state = try await vaultState(cell, as: owner)
        XCTAssertEqual(state[Field.phase], .string("ready"))

        // Custody answers with another key than the sealed one.
        custodyFailure = (.keyNotExpected, 1)
        try await assertRefusedRestart(definition, .custodianKeyNotExpected, expectedBytes: good)
        custodyFailure = nil
    }

    func testUndecodableSnapshotBytesGiveARefusedPhaseNotAnUnloadableCell() async throws {
        let parties = try await makeParties()
        let owner = parties.cellOwner
        let definition = try makeDefinition(parties)
        var cell = try await startFresh(definition)
        try await createGroup(in: cell, definition: definition, parties: parties)
        let good = try XCTUnwrap(cell.persistedSnapshotData)
        let uuid = cell.uuid
        let seal = try await sealJSON(definition, signedBy: parties.founders)

        let damaged: [(String, Data)] = [
            ("not JSON", Data("not a snapshot".utf8)),
            ("empty", Data()),
            ("cut off", good.prefix(good.count / 2)),
            ("another JSON document", Data("{\"schema\":\"haven.organization-vault-snapshot.v1\"}".utf8)),
            ("random bytes", Data((0..<64).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ 11) })),
        ]
        for (name, bytes) in damaged {
            try await rewriteStoredSnapshot(of: cell) { _ in bytes }

            // The cell still loads from storage and resolves by endpoint.
            cell = try await restartVault(definition)
            XCTAssertEqual(cell.uuid, uuid, name)
            let resolved = try await resolver.cellAtEndpoint(endpoint: FixtureGroup.vaultEndpoint, requester: owner)
            XCTAssertTrue(resolved === cell, name)
            let state = try await vaultState(cell, as: owner)
            assertRefused(state, .snapshotUndecodable)
            // Damaged storage inside the genesis window is not empty storage.
            XCTAssertLessThan(clock.now, try XCTUnwrap(GroupDefinition.date(FixtureGroup.genesisOpenUntil)))
            await assertGenesisRefused(cell, genesisPayload(seal), as: owner, .notReady(.snapshotUndecodable))
            let storedData = try await storedSnapshotData(uuid: uuid)
            XCTAssertEqual(storedData, bytes, "\(name): bytes left as found")
        }
    }

    /// A snapshot field that is there but is not bytes is a damaged snapshot,
    /// never an absent one: read as absent it would open genesis inside the
    /// window.
    func testSnapshotFieldThatIsNotBytesIsADamagedSnapshotNotAnEmptyStore() async throws {
        let parties = try await makeParties()
        let owner = parties.cellOwner
        let definition = try makeDefinition(parties)
        var cell = try await startFresh(definition)
        try await createGroup(in: cell, definition: definition, parties: parties)
        let uuid = cell.uuid
        let seal = try await sealJSON(definition, signedBy: parties.founders)

        let notBytes: [(String, Any)] = [
            ("a number", 7),
            ("an object", ["schema": "haven.organization-vault-snapshot.v1"]),
            ("a list", [1, "to"] as [Any]),
            ("a string that is not base64", "ikke base64 !!"),
        ]
        for (name, value) in notBytes {
            try await rewriteStoredField(of: cell, "snapshotData", to: value)
            let found = try await storedVaultCellField(uuid: uuid, "snapshotData")
            XCTAssertEqual(found, try jsonText(value), "\(name): the file holds the field as it was written")

            cell = try await restartVault(definition)
            XCTAssertEqual(cell.uuid, uuid, name)
            let state = try await vaultState(cell, as: owner)
            assertRefused(state, .snapshotUndecodable)
            XCTAssertLessThan(clock.now, try XCTUnwrap(GroupDefinition.date(FixtureGroup.genesisOpenUntil)))
            await assertGenesisRefused(cell, genesisPayload(seal), as: owner, .notReady(.snapshotUndecodable))
            let after = try await storedVaultCellField(uuid: uuid, "snapshotData")
            XCTAssertEqual(after, found, "\(name): left as found")
        }
    }

    /// A stop record that cannot be read must not become "not stopped". The
    /// cell file does not load, which a host reports as storage unavailable.
    func testStopFieldThatCannotBeReadDoesNotLoadAsAnUnstoppedVault() async throws {
        let parties = try await makeParties()
        let definition = try makeDefinition(parties)
        let cell = try await startFresh(definition)
        try await createGroup(in: cell, definition: definition, parties: parties)

        let record: [String: Any] = [
            "receiptID": "r-1", "at": FixtureGroup.sealedAt, "byUUID": "u-1", "reason": "Stoppet av drift.",
        ]
        let readable = try JSONDecoder().decode(
            OrganizationVaultCell.self, from: try vaultCellJSON(cell, replacing: "stop", with: record)
        )
        XCTAssertEqual(readable.stopRecord?.receiptID, "r-1", "the field is the one the cell reads")

        var cutShort = record
        cutShort.removeValue(forKey: "at")
        let unreadable: [(String, Any)] = [
            ("a string", "x"),
            ("a number", 7),
            ("a list", [record]),
            ("a record with a field missing", cutShort),
        ]
        for (name, value) in unreadable {
            let json = try vaultCellJSON(cell, replacing: "stop", with: value)
            XCTAssertThrowsError(try JSONDecoder().decode(OrganizationVaultCell.self, from: json), name)
        }
        // The same for the anchor the file names: unreadable is not "none".
        for (name, value) in [("a number", 7 as Any), ("a list", ["entity:x"] as Any), ("an object", ["id": "entity:x"] as Any)] {
            let json = try vaultCellJSON(cell, replacing: "groupAnchorID", with: value)
            XCTAssertThrowsError(try JSONDecoder().decode(OrganizationVaultCell.self, from: json), name)
        }
    }

    // MARK: Linked identities

    /// An identity linked to the group's cell identity as "the same entity"
    /// is not the cell owner here. Two things say so, and each is shown on
    /// its own: the cell marks its owner as an organization, and the
    /// owner-only keys refuse a linked-identity proof even when the node
    /// would accept it.
    func testAnIdentityLinkedToTheCellOwnerIsNotLetInAsTheOwner() async throws {
        let parties = try await makeParties()
        let owner = parties.cellOwner
        let founder = try XCTUnwrap(parties.founders.first)
        let definition = try makeDefinition(parties)
        let cell = try await startFresh(definition)
        try await createGroup(in: cell, definition: definition, parties: parties)
        let seal = try await sealJSON(definition, signedBy: parties.founders)
        let roleValue = ValueType.object(try rolePayload(subject: founder, proposer: founder))

        let linked = try await identity("linked-device")
        let record = IdentityLinkRecord(
            linkID: "link-\(linked.uuid)",
            entityBinding: EntityBindingDescriptor(
                mode: .localEntityAnchor,
                entityAnchorReference: EntityGenesisService.anchorReference
            ),
            linkedIdentity: try descriptor(linked),
            approvedDomains: [cell.identityDomain],
            approvedIdentityContexts: [],
            approvedScopes: [IdentityLinkScope.sameEntity],
            issuerIdentityUUID: owner.uuid,
            issuerType: .existingDevice,
            status: .active,
            linkedAt: FixtureGroup.sealedAt
        )
        linkedOwnerUUIDs.append(owner.uuid)

        func assertOwnerOnlyKeysDenied(_ when: String, line: UInt = #line) async {
            for key in OrganizationVaultCellContract.ownerOnlyReads.sorted() {
                await assertDenied("\(key) read by a linked identity, \(when)", line: line) {
                    try await cell.get(keypath: key, requester: linked)
                }
            }
            let sets: [(String, ValueType)] = [
                (OrganizationVaultCellContract.genesis, genesisPayload(seal)),
                (OrganizationVaultCellContract.propose, roleValue),
                (OrganizationVaultCellContract.sign, signPayload(bundleJSON: Data(), payloadJSON: Data())),
            ]
            for (key, payload) in sets {
                await assertDenied("\(key) by a linked identity, \(when)", line: line) {
                    try await cell.set(keypath: key, value: payload, requester: linked)
                }
            }
        }

        // The cell marked its owner as an organization when it started, so
        // the node gives the link no owner proof.
        let marked = await IdentityLinkRegistry.shared.isOrganization(ownerUUID: owner.uuid)
        XCTAssertTrue(marked)
        await IdentityLinkRegistry.shared.restore(ownerUUID: owner.uuid, records: [record])
        var decision = await cell.authorizationDecision(
            requestedAccess: "r---", at: OrganizationVaultCellContract.state, for: linked
        )
        XCTAssertFalse(decision.allowed)
        await assertOwnerOnlyKeysDenied("with the owner marked as an organization")

        // With the mark gone the node does accept the link as owner proof.
        // The owner-only keys still do not.
        await IdentityLinkRegistry.shared.clear(ownerUUID: owner.uuid)
        await IdentityLinkRegistry.shared.restore(ownerUUID: owner.uuid, records: [record])
        decision = await cell.authorizationDecision(
            requestedAccess: "r---", at: OrganizationVaultCellContract.state, for: linked
        )
        XCTAssertTrue(decision.allowed, "the link is one the node accepts")
        XCTAssertEqual(decision.path, .ownerProof)
        XCTAssertEqual(decision.reasonCode, "linked_identity_proof")
        await assertOwnerOnlyKeysDenied("with a link the node accepts")

        // The owner itself is still let in, and nothing was signed meanwhile.
        let state = try await vaultState(cell, as: owner)
        XCTAssertEqual(state[Field.phase], .string("ready"))
        XCTAssertEqual(state[Field.journalCount], .integer(1))
    }

    func testRefusalCodesCarryNothingFromTheSnapshot() async throws {
        let parties = try await makeParties()
        let owner = parties.cellOwner
        let definition = try makeDefinition(parties)
        var cell = try await startFresh(definition)
        try await createGroup(in: cell, definition: definition, parties: parties)
        let good = try XCTUnwrap(cell.persistedSnapshotData)
        let seal = try await sealJSON(definition, signedBy: parties.founders)

        let hostile = "<script>alert('fra lagringen')</script> DROP TABLE roles;"
        let cases: [(GroupEntityRefusal, (inout OrganizationVaultSnapshot) -> Void)] = [
            (.snapshotSchemaUnsupported, { $0.schema = hostile }),
            (.credentialTypeNotExpected, { $0.credentialType = hostile }),
            (.sealNotExpected, { $0.seal.displayName = hostile }),
        ]
        for (code, change) in cases {
            try await rewriteStoredSnapshot(of: cell) { _ in try self.changedSnapshot(good, change) }
            let storedData = try await storedSnapshotData(uuid: cell.uuid)
            let stored = try XCTUnwrap(storedData)
            XCTAssertTrue(String(decoding: stored, as: UTF8.self).contains("DROP TABLE roles"), "the hostile text is in storage")

            cell = try await restartVault(definition)
            let state = try await vaultState(cell, as: owner)
            assertRefused(state, code)
            let shown = try canonicalJSON(ValueType.object(state))
            XCTAssertFalse(shown.contains("script"), shown)
            XCTAssertFalse(shown.contains("DROP"), shown)
            XCTAssertFalse(shown.contains(definition.displayName), "nothing about the group either: \(shown)")

            do {
                _ = try await cell.set(keypath: OrganizationVaultCellContract.genesis,
                                       value: genesisPayload(seal), requester: owner)
                XCTFail("genesis accepted on a refused vault")
            } catch let error as OrganizationVaultCellError {
                XCTAssertEqual(error, .notReady(code))
                XCTAssertEqual(error.reasonCode, code.rawValue)
                XCTAssertFalse(String(describing: error).contains("DROP"))
            }
        }
    }

    // MARK: Nothing is written while starting

    func testNothingIsPersistedDuringInstall() async throws {
        let parties = try await makeParties()
        let owner = parties.cellOwner
        let definition = try makeDefinition(parties)

        // The counter is wired: creating the group writes the cell file.
        let first = try await startFresh(definition)
        let beforeGenesis = storage.successfulWrites
        try await createGroup(in: first, definition: definition, parties: parties)
        XCTAssertGreaterThan(storage.successfulWrites, beforeGenesis)
        XCTAssertEqual(storage.storedUUIDs, [first.uuid])
        let uuid = first.uuid
        let good = try XCTUnwrap(first.persistedSnapshotData)

        // Start with a snapshot present: install must finish, and must not
        // write. A persist from inside install would wait for itself.
        var attempts = storage.writeAttempts
        clock.now = FixtureGroup.afterGenesis
        try await boot()
        let booted = try XCTUnwrap(host)
        let next = try XCTUnwrap(resolver)
        let stop = try ledgerStop()
        let phase = try await withTimeout(seconds: 20, "vault cell install with a snapshot present") {
            _ = try await booted.registerVault(definition, plan: .restore(uuid: uuid, genesisRecorded: false), stop: stop)
            let cell = try await next.cellAtEndpoint(endpoint: FixtureGroup.vaultEndpoint, requester: owner)
            guard let vault = cell as? OrganizationVaultCell else { return "not the vault cell" }
            let value = try await vault.get(keypath: OrganizationVaultCellContract.state, requester: owner)
            guard case .object(let object) = value, case .string(let phase)? = object["phase"] else {
                return "unreadable"
            }
            return phase + ":" + cell.uuid
        }
        XCTAssertEqual(phase, "ready:" + uuid)
        XCTAssertEqual(storage.writeAttempts, attempts, "restoring a vault writes nothing")

        // The same for a start that ends refused.
        let resolvedAgain = try await next.cellAtEndpoint(endpoint: FixtureGroup.vaultEndpoint, requester: owner)
        let cell = try XCTUnwrap(resolvedAgain as? OrganizationVaultCell)
        try await rewriteStoredSnapshot(of: cell) { _ in Data("damaged".utf8) }
        XCTAssertEqual(storage.writeAttempts, attempts + 1, "the test's own rewrite is the only write")
        attempts = storage.writeAttempts
        let refused = try await restartVault(definition)
        let state = try await vaultState(refused, as: owner)
        assertRefused(state, .snapshotUndecodable)
        XCTAssertEqual(storage.writeAttempts, attempts)
        XCTAssertNotEqual(good, refused.persistedSnapshotData)

        // And for the cell of a group nobody registered.
        try await boot()
        let unregistered = try await restoreUnregistered(uuid: uuid, owner: owner, on: resolver)
        await assertPhase(unregistered, .refused(.notRegistered))
        XCTAssertEqual(storage.writeAttempts, attempts)
    }
}
