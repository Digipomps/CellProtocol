// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
import CellBaseTestSupport
@_spi(Testing) @testable import CellBase

// The vault cell is bound to its group through its own resolver and its
// proven owner key, and only as the cell the host recorded as the group's
// vault. Nothing in the process and nothing the cell has stored can bind it:
// the stored anchor can only refuse. One host per resolver, and what a host
// registers creates no identity and deletes nothing.

final class OrganizationVaultCellBindingTests: GroupVaultCellTestCase {

    /// A second group with its own keys, which a test host may run.
    private func makeSecondGroup(slug: String = "another-group") async throws -> (GroupDefinition, Parties) {
        let anchor = try GroupAnchor(slug: slug)
        let parties = Parties(
            founders: [try await identity("founder:\(slug)")],
            custodian: try await identity(anchor.custodianContext),
            cellOwner: try await identity(anchor.ownerContext)
        )
        linkedOwnerUUIDs.append(parties.cellOwner.uuid)
        let definition = try GroupDefinition(validating: GroupDefinition.Draft(
            anchor: anchor,
            displayName: "Another group",
            credentialType: "AnotherRoleCredential",
            ownershipTemplateID: OwnershipAgreement.oneAlone.templateID,
            sealedAt: FixtureGroup.sealedAt,
            timeZoneID: "UTC",
            initialRoles: .open,
            purposePrefix: "purpose://test.\(slug).",
            founders: try parties.founders.map(descriptor),
            custodianKey: try descriptor(parties.custodian),
            cellOwnerKey: try descriptor(parties.cellOwner),
            keyCustody: .softwareTestKeyAllowed,
            trust: .pinned(genesisOpenUntil: FixtureGroup.genesisOpenUntil)
        ))
        return (definition, parties)
    }

    // MARK: The stored anchor can only refuse

    func testACellFileThatNamesAnotherGroupIsRefused() async throws {
        let parties = try await makeParties()
        let owner = parties.cellOwner
        let founder = try XCTUnwrap(parties.founders.first)
        let definition = try makeDefinition(parties)
        var cell = try await startFresh(definition)
        XCTAssertNil(cell.storedGroupAnchorID, "a cell that has written nothing of its own names no group")
        try await createGroup(in: cell, definition: definition, parties: parties)
        XCTAssertEqual(cell.storedGroupAnchorID, definition.anchor.id)
        let uuid = cell.uuid
        let seal = try await sealJSON(definition, signedBy: parties.founders)

        // Someone with the disk makes the file name another group.
        try await rewriteStoredField(of: cell, "groupAnchorID", to: "entity:someone-else")
        let atRest = try XCTUnwrap(storage.storedBytes(uuid: uuid))
        cell = try await restartVault(definition)
        XCTAssertEqual(cell.uuid, uuid)
        XCTAssertEqual(cell.storedGroupAnchorID, "entity:someone-else")
        var state = try await vaultState(cell, as: owner)
        assertRefused(state, .groupBindingMismatch)
        XCTAssertEqual(state[Field.keyIsExportable], .null, "the start sequence never ran")
        await assertGenesisRefused(cell, genesisPayload(seal), as: owner, .notReady(.groupBindingMismatch))
        let roleValue = ValueType.object(try rolePayload(subject: founder, proposer: founder))
        await assertVaultError(.notReady(.groupBindingMismatch), "propose in a cell bound elsewhere") {
            try await cell.set(keypath: OrganizationVaultCellContract.propose, value: roleValue, requester: owner)
        }
        await assertVaultError(.notReady(.groupBindingMismatch), "ledger of a cell bound elsewhere") {
            try await cell.get(keypath: OrganizationVaultCellContract.ledger, requester: owner)
        }
        let issuerDID = try IdentityLinkProtocolService.did(for: definition.custodianKey)
        await CredentialStatusRegistry.shared.clear()
        cell = try await restartVault(definition)
        let mirrored = await CredentialStatusRegistry.shared.hasMirror(issuerDID: issuerDID)
        XCTAssertFalse(mirrored, "a cell bound elsewhere offers no status list")
        XCTAssertEqual(storage.storedBytes(uuid: uuid), atRest, "and writes nothing")

        // A stored anchor never binds: the file naming the right group is
        // bound by the table, and with no group registered it is nobody's.
        try await rewriteStoredField(of: cell, "groupAnchorID", to: definition.anchor.id)
        try await boot()
        let unregistered = try await restoreUnregistered(uuid: uuid, owner: owner, on: resolver)
        XCTAssertEqual(unregistered.storedGroupAnchorID, definition.anchor.id)
        state = try await vaultState(unregistered, as: owner)
        assertRefused(state, .notRegistered)

        // Registered again, it is the group's vault.
        cell = try await restartVault(definition)
        state = try await vaultState(cell, as: owner)
        XCTAssertEqual(state[Field.phase], .string("ready"))
    }

    // MARK: Found at every access

    func testACellServesNothingUntilTheHostHasRecordedItAsTheGroupsVault() async throws {
        let parties = try await makeParties()
        let owner = parties.cellOwner
        let definition = try makeDefinition(parties)
        try await boot()
        let registration = try await host.registerVault(definition, plan: .none)
        XCTAssertNil(registration.cell)
        XCTAssertNil(registration.refusal)
        XCTAssertNil(host.entry(for: definition.anchor)?.state.vaultCellUUID)

        // Built and stored, and not bound yet.
        let cell = try await host.createVaultCell(for: definition, owner: owner)
        XCTAssertEqual(storage.storedUUIDs, [cell.uuid], "the cell file is on disk before the cell is bound")
        var state = try await vaultState(cell, as: owner)
        assertRefused(state, .notRegistered)
        let seal = try await sealJSON(definition, signedBy: parties.founders)
        await assertGenesisRefused(cell, genesisPayload(seal), as: owner, .notReady(.notRegistered))
        XCTAssertNil(cell.persistedSnapshotData)

        // Bound, the same cell object finds its group at the next access.
        try host.bindVaultCell(uuid: cell.uuid, to: definition.anchor)
        state = try await vaultState(cell, as: owner)
        XCTAssertEqual(state[Field.phase], .string("awaitingGenesis"))
        XCTAssertEqual(state[Field.keyIsExportable], .bool(true))
        state = try await createGroup(in: cell, definition: definition, parties: parties)
        XCTAssertEqual(state[Field.phase], .string("ready"))

        // A group's vault cell, once set, stays.
        XCTAssertThrowsError(try host.bindVaultCell(uuid: UUID().uuidString, to: definition.anchor))
        XCTAssertEqual(host.entry(for: definition.anchor)?.state.vaultCellUUID, cell.uuid)
    }

    func testAnotherCellWithTheGroupsOwnerKeyIsNotItsVault() async throws {
        let parties = try await makeParties()
        let owner = parties.cellOwner
        let definition = try makeDefinition(parties)
        let vaultCell = try await startFresh(definition)
        let seal = try await sealJSON(definition, signedBy: parties.founders)

        // Same resolver, same owner key, same class: only the UUID the host
        // recorded tells them apart.
        let other = try await unregisteredVaultCell(named: "SecondVault", owner: owner, on: resolver)
        XCTAssertNotEqual(other.uuid, vaultCell.uuid)
        var state = try await vaultState(other, as: owner)
        assertRefused(state, .groupBindingMismatch)
        await assertGenesisRefused(other, genesisPayload(seal), as: owner, .notReady(.groupBindingMismatch))
        XCTAssertNil(other.persistedSnapshotData)
        // The node owner is the operator of that cell too, and its stop
        // reaches neither the group nor the node ledger.
        let stopped = try await requestStop(on: other, as: nodeOwner, reason: "Stoppet av drift, feil celle.")
        XCTAssertEqual(stopped[Operate.recorded], .bool(false))
        XCTAssertNil(try ledgerStop())
        XCTAssertNil(host.entry(for: definition.anchor)?.state.stop)

        // The group's vault is untouched and creates the group.
        state = try await createGroup(in: vaultCell, definition: definition, parties: parties)
        XCTAssertEqual(state[Field.phase], .string("ready"))
        XCTAssertEqual(state[Field.stopped], .bool(false))
        state = try await vaultState(other, as: owner)
        assertRefused(state, .groupBindingMismatch)
    }

    // MARK: Many groups, many resolvers

    func testTwoGroupsOnOneResolverEachHaveTheirOwnVault() async throws {
        let parties = try await makeParties()
        let definition = try makeDefinition(parties)
        let (otherDefinition, otherParties) = try await makeSecondGroup()
        let first = try await startFresh(definition)
        let registration = try await host.registerVault(otherDefinition, plan: .create)
        XCTAssertNil(registration.refusal)
        let second = try XCTUnwrap(registration.cell)
        XCTAssertNotEqual(first.uuid, second.uuid)
        let names = await host.protectedCellNames
        XCTAssertTrue(names.isSuperset(of: [
            GroupNames.folded(definition.names.vault), GroupNames.folded(otherDefinition.names.vault),
        ]))

        // Each takes its own seal and refuses the other's.
        let seal = try await sealJSON(definition, signedBy: parties.founders)
        let otherSeal = try await sealJSON(otherDefinition, signedBy: otherParties.founders)
        await assertGenesisRefused(first, genesisPayload(otherSeal), as: parties.cellOwner, .invalidPayload("seal_not_expected"))
        await assertGenesisRefused(second, genesisPayload(seal), as: otherParties.cellOwner, .invalidPayload("seal_not_expected"))
        // The owner of one is nobody in the other.
        await assertDenied("state of the second group read by the first group's owner") {
            try await second.get(keypath: OrganizationVaultCellContract.state, requester: parties.cellOwner)
        }

        try await createGroup(in: first, definition: definition, parties: parties)
        try await createGroup(in: second, definition: otherDefinition, parties: otherParties)
        var firstState = try await vaultState(first, as: parties.cellOwner)
        var secondState = try await vaultState(second, as: otherParties.cellOwner)
        XCTAssertEqual(firstState[Field.credentialType], .string(definition.credentialType))
        XCTAssertEqual(secondState[Field.credentialType], .string(otherDefinition.credentialType))
        XCTAssertEqual(firstState[Field.issuerDID], .string(try IdentityLinkProtocolService.did(for: definition.custodianKey)))
        XCTAssertEqual(secondState[Field.issuerDID], .string(try IdentityLinkProtocolService.did(for: otherDefinition.custodianKey)))
        XCTAssertNotEqual(firstState[Field.sealHash], secondState[Field.sealHash])
        XCTAssertEqual(first.storedGroupAnchorID, definition.anchor.id)
        XCTAssertEqual(second.storedGroupAnchorID, otherDefinition.anchor.id)

        // One is stopped. The other signs on.
        try await requestStop(on: first, as: nodeOwner, reason: "Stoppet av drift etter varsel.")
        firstState = try await vaultState(first, as: parties.cellOwner)
        secondState = try await vaultState(second, as: otherParties.cellOwner)
        XCTAssertEqual(firstState[Field.stopped], .bool(true))
        XCTAssertEqual(secondState[Field.stopped], .bool(false))
        XCTAssertNotNil(try ledgerStop(of: definition.anchor))
        XCTAssertNil(try ledgerStop(of: otherDefinition.anchor))
        let student = try await identity("student:ada")
        let otherFounder = try XCTUnwrap(otherParties.founders.first)
        try await issueRole(to: student, approvedBy: [otherFounder], in: second, as: otherParties.cellOwner)

        // A restart brings both back, each from its own file.
        let firstUUID = first.uuid
        let secondUUID = second.uuid
        try await boot()
        let restoredSecond = try await host.registerVault(
            otherDefinition, plan: .restore(uuid: secondUUID), stop: try ledgerStop(of: otherDefinition.anchor))
        let restoredFirst = try await host.registerVault(
            definition, plan: .restore(uuid: firstUUID), stop: try ledgerStop(of: definition.anchor))
        firstState = try await vaultState(try XCTUnwrap(restoredFirst.cell), as: parties.cellOwner)
        secondState = try await vaultState(try XCTUnwrap(restoredSecond.cell), as: otherParties.cellOwner)
        XCTAssertEqual(firstState[Field.phase], .string("ready"))
        XCTAssertEqual(firstState[Field.stopped], .bool(true))
        XCTAssertEqual(firstState[Field.journalCount], .integer(1))
        XCTAssertEqual(secondState[Field.phase], .string("ready"))
        XCTAssertEqual(secondState[Field.stopped], .bool(false))
        XCTAssertEqual(secondState[Field.journalCount], .integer(2))

        // The files swapped between the groups bind neither.
        try await boot()
        let swapped = try await host.registerVault(definition, plan: .restore(uuid: secondUUID))
        XCTAssertEqual(swapped.refusal, .cellOwnerNotExpected, "another group's cell file is not this group's vault")
        XCTAssertNil(swapped.cell)
        let known = await resolver.resolveOwnerPolicy(named: definition.names.vault)
        XCTAssertNil(known)
    }

    func testTwoResolversInOneProcessShareNoGroupAndNoOperator() async throws {
        let parties = try await makeParties()
        let owner = parties.cellOwner
        let definition = try makeDefinition(parties)
        let cellA = try await startFresh(definition)
        let hostA = try XCTUnwrap(host)
        let ownerA = try XCTUnwrap(nodeOwner)
        try await createGroup(in: cellA, definition: definition, parties: parties)

        // A second resolver with its own host and its own node owner.
        let resolverB = makeResolver(on: InMemoryCellStorage())
        let ownerB = try await identity("node-owner-b")
        let hostB = try await GroupEntityHost(
            testing: resolverB, identityVault: vault, nodeOwner: ownerB,
            adapters: makeAdapters(custody: GroupTestCustody(vault: vault)), clock: clock)
        XCTAssertNil(hostB.entry(for: definition.anchor), "what one resolver's host registered is not on the other")
        XCTAssertNotNil(hostA.entry(for: definition.anchor))

        // The same owner's cell on the other resolver has no group there.
        let cellB = try await unregisteredVaultCell(owner: owner, on: resolverB)
        let state = try await vaultState(cellB, as: owner)
        assertRefused(state, .notRegistered)

        // Each resolver's operator is its own host's node owner.
        let probe = OrganizationVaultCellContract.operatorAdmission
        let aOnA = try await cellA.get(keypath: probe, requester: ownerA)
        let bOnA = try await cellA.get(keypath: probe, requester: ownerB)
        let aOnB = try await cellB.get(keypath: probe, requester: ownerA)
        let bOnB = try await cellB.get(keypath: probe, requester: ownerB)
        XCTAssertEqual([aOnA, bOnA, aOnB, bOnB], [.bool(true), .bool(false), .bool(false), .bool(true)])
        do {
            try await requestStop(on: cellA, as: ownerB, reason: "Stoppet fra en annen node.")
            XCTFail("another resolver's node owner stopped the vault")
        } catch let error as GroupTestOperatorError {
            XCTAssertEqual(error, .agreementRejected)
        }
        XCTAssertNil(cellA.stopRecord)

        // A name the resolver already knows as somebody else's cell is not
        // taken over by a registration.
        do {
            _ = try await hostB.registerVault(definition, plan: .create)
            XCTFail("the registration took over a name it did not add")
        } catch let refused as GroupEntityRefused {
            XCTAssertEqual(refused.code, .definitionConflict)
        }
        XCTAssertNil(hostB.entry(for: definition.anchor))

        // And nothing of it is on the process-wide resolver.
        XCTAssertNil(CellResolver.sharedInstance.groupTable.entry(for: definition.anchor))
        XCTAssertNil(CellResolver.sharedInstance.groupTable.hostContext)
    }

    /// The process-wide defaults hold other keys under the very contexts the
    /// group uses, and another storage. The group runs on what its host was
    /// given and touches none of it.
    func testNothingIsReadFromOrWrittenToTheProcessWideDefaults() async throws {
        let parties = try await makeParties()
        let owner = parties.cellOwner
        let founder = try XCTUnwrap(parties.founders.first)
        let definition = try makeDefinition(parties)

        let decoyVault = EphemeralIdentityVault()
        let decoyOwner = await decoyVault.identity(for: definition.anchor.ownerContext, makeNewIfNotFound: true)
        let decoyCustodian = await decoyVault.identity(for: definition.anchor.custodianContext, makeNewIfNotFound: true)
        XCTAssertNotEqual(decoyOwner?.uuid, owner.uuid)
        XCTAssertNotEqual(decoyCustodian?.uuid, parties.custodian.uuid)
        CellBase.defaultIdentityVault = decoyVault
        let processWide = InMemoryCellStorage()

        let cell = try await startFresh(definition)
        // From here the process-wide storage is another one than the
        // resolver's.
        CellBase.typedCellUtility = TypedCellUtility(storage: processWide)
        try await createGroup(in: cell, definition: definition, parties: parties)
        let student = try await identity("student:ada")
        let credential = try await issueRole(to: student, approvedBy: [founder], in: cell, as: owner)
        XCTAssertEqual(credential.proof.verificationMethod, definition.custodianKey.uuid)
        try await requestStop(on: cell, as: nodeOwner, reason: "Stoppet av drift etter varsel.")
        try await requestResume(on: cell, as: nodeOwner)
        let state = try await vaultState(cell, as: owner)
        XCTAssertEqual(state[Field.phase], .string("ready"))
        XCTAssertEqual(state[Field.journalCount], .integer(2))
        XCTAssertEqual(processWide.writeAttempts, 0, "nothing was written to the process-wide storage")
        XCTAssertEqual(processWide.loadAttempts, 0, "and nothing was read from it")
        let stored = try await storedSnapshot(of: cell)
        XCTAssertEqual(stored.journal.count, 2)

        // A restart with a process-wide storage that holds another file for
        // the same UUID: the host does not let that file in as the vault.
        let older = InMemoryCellStorage()
        let emptyTwin = try JSONDecoder().decode(
            OrganizationVaultCell.self, from: try vaultCellJSON(cell, replacing: "snapshotData", with: nil))
        try older.storeCell(cellName: String(describing: OrganizationVaultCell.self), cell: emptyTwin, uuid: cell.uuid)
        let otherUtility = TypedCellUtility(storage: older)
        try otherUtility.registerIfNeeded(
            name: String(describing: OrganizationVaultCell.self), type: OrganizationVaultCell.self)
        CellBase.typedCellUtility = otherUtility
        clock.now = FixtureGroup.duringGenesis
        try await boot()
        let registration = try await host.registerVault(definition, plan: .restore(uuid: cell.uuid))
        XCTAssertNil(registration.cell, "an empty vault inside the genesis window is what the other file would give")
        XCTAssertEqual(registration.refusal, .cellRestoreRejected)
        XCTAssertEqual(host.entry(for: definition.anchor)?.state.refusal, .cellRestoreRejected)
        // Whatever the name now resolves to serves nothing.
        if let resolved = try? await resolver.cellAtEndpoint(endpoint: FixtureGroup.vaultEndpoint, requester: owner),
           let twin = resolved as? OrganizationVaultCell {
            let twinState = try await vaultState(twin, as: owner)
            assertRefused(twinState, .cellRestoreRejected)
            let seal = try await sealJSON(definition, signedBy: parties.founders)
            await assertGenesisRefused(twin, genesisPayload(seal), as: owner, .notReady(.cellRestoreRejected))
        }
        XCTAssertEqual(older.writeAttempts, 1, "only the test wrote there")
        let genuine = try await storedSnapshot(of: cell)
        XCTAssertEqual(genuine.journal.count, 2, "the resolver's own file is as it was")
    }

    // MARK: One host per resolver

    func testASecondHostOnTheSameResolverIsRefused() async throws {
        let parties = try await makeParties()
        let definition = try makeDefinition(parties)
        let cell = try await startFresh(definition)
        let intruder = try await identity("another-node-owner")

        do {
            _ = try await GroupEntityHost(
                testing: resolver, identityVault: vault, nodeOwner: intruder,
                adapters: makeAdapters(custody: GroupTestCustody(vault: vault)), clock: GroupTestClock(FixtureGroup.afterGenesis))
            XCTFail("a second host was attached")
        } catch let refused as GroupEntityRefused {
            XCTAssertEqual(refused.code, .hostAlreadyAttached)
        }
        // The same for one made the production way.
        do {
            _ = try await GroupEntityHost(
                resolver: resolver, identityVault: vault, nodeOwner: intruder,
                adapters: makeAdapters(custody: GroupTestCustody(vault: vault)))
            XCTFail("a second host was attached")
        } catch let refused as GroupEntityRefused {
            XCTAssertEqual(refused.code, .hostAlreadyAttached)
        }

        // The first host is still the host: its node owner is the operator,
        // its clock is the clock, and its registration stands.
        let probe = OrganizationVaultCellContract.operatorAdmission
        let ownerProbe = try await cell.get(keypath: probe, requester: nodeOwner)
        let intruderProbe = try await cell.get(keypath: probe, requester: intruder)
        XCTAssertEqual(ownerProbe, .bool(true))
        XCTAssertEqual(intruderProbe, .bool(false))
        await assertPhase(cell, .awaitingGenesis, "the intruder's clock is after the window")
        let again = try await host.registerVault(definition, plan: .create)
        XCTAssertTrue(again.cell === cell)
    }

    func testNoHostIsMadeForANodeOwnerWhoseKeyTheVaultCannotUse() async throws {
        let bare = makeResolver(on: storage)
        let adapters = makeAdapters(custody: GroupTestCustody(vault: vault))

        // An identity another vault holds.
        let away = EphemeralIdentityVault()
        let made = await away.identity(for: "node-owner", makeNewIfNotFound: true)
        let absent = try XCTUnwrap(made)
        await XCTAssertThrowsErrorAsync(
            try await GroupEntityHost(testing: bare, identityVault: self.vault, nodeOwner: absent, adapters: adapters, clock: self.clock)
        ) { error in
            XCTAssertEqual(error as? GroupEntityHostError, .nodeOwnerUnavailable)
        }
        // The right identity while its key does not answer.
        vault.failSigning(of: nodeOwner)
        await XCTAssertThrowsErrorAsync(
            try await GroupEntityHost(testing: bare, identityVault: self.vault, nodeOwner: self.nodeOwner, adapters: adapters, clock: self.clock)
        ) { error in
            XCTAssertEqual(error as? GroupEntityHostError, .nodeOwnerUnavailable)
        }
        vault.restoreSigning()
        XCTAssertNil(bare.groupTable.hostContext, "a host that was not made is not attached")

        // Nothing was left behind: the resolver takes a host.
        let host = try await GroupEntityHost(
            testing: bare, identityVault: vault, nodeOwner: nodeOwner, adapters: adapters, clock: clock)
        XCTAssertNotNil(bare.groupTable.hostContext)
        XCTAssertEqual(bare.groupTable.hostContext?.isTestHost, true)
        let names = await host.protectedCellNames
        XCTAssertEqual(names, [])
    }

    /// A host made the production way has no clock to set, and nothing its
    /// cells serve says `testHost`.
    func testAProductionHostServesNoTestHostMark() async throws {
        let parties = try await makeParties()
        let owner = parties.cellOwner
        // No genesis window, so the answer does not depend on today's date.
        let definition = try makeDefinition(parties, genesisOpenUntil: nil)
        let bare = makeResolver(on: storage)
        let production = try await GroupEntityHost(
            resolver: bare, identityVault: vault, nodeOwner: nodeOwner,
            adapters: makeAdapters(custody: GroupTestCustody(vault: vault)))
        XCTAssertEqual(bare.groupTable.hostContext?.isTestHost, false)
        let registration = try await production.registerVault(definition, plan: .create)
        let cell = try XCTUnwrap(registration.cell)

        let state = try await vaultState(cell, as: owner)
        XCTAssertEqual(Set(state.keys), Field.refusedFields, "four fields, and no mark")
        XCTAssertEqual(state[Field.refusal], .string(GroupEntityRefusal.snapshotMissing.rawValue))
        XCTAssertEqual(state[Field.keyIsExportable], .bool(true), "the software key is labelled all the same")
        let request = operatorRequest(for: cell, grants: Self.operateGrants)
        request.signatories = [nodeOwner]
        let contract = await cell.addAgreement(request, for: nodeOwner)
        XCTAssertEqual(contract, .signed)
        let operatorView = try await operateState(cell, as: nodeOwner)
        XCTAssertEqual(Set(operatorView.keys), Operate.stateFields)
    }

    // MARK: Registration

    func testRegisteringTheSameDefinitionAgainReturnsWhatTheFirstCallMade() async throws {
        let parties = try await makeParties()
        let definition = try makeDefinition(parties)
        let cell = try await startFresh(definition)
        let writes = storage.writeAttempts

        let again = try await host.registerVault(definition, plan: .create)
        XCTAssertTrue(again.cell === cell)
        XCTAssertNil(again.refusal)
        let asRestore = try await host.registerVault(definition, plan: .restore(uuid: UUID().uuidString))
        XCTAssertTrue(asRestore.cell === cell, "the cell the group has is the cell it keeps")
        XCTAssertEqual(storage.storedUUIDs, [cell.uuid])
        XCTAssertEqual(storage.writeAttempts, writes)

        // The same anchor with another definition is not registered over it.
        let changed = try makeDefinition(parties) { $0.credentialType = "AnotherRoleCredential" }
        await assertRegistrationThrows(.definitionConflict, changed, plan: .create)
        XCTAssertEqual(host.entry(for: definition.anchor)?.definition, definition)
        await assertPhase(cell, .awaitingGenesis)
    }

    func testStartAndRestoreCreateNoIdentityAndDeleteNoStorage() async throws {
        let parties = try await makeParties()
        let owner = parties.cellOwner
        let founder = try XCTUnwrap(parties.founders.first)
        let definition = try makeDefinition(parties)
        _ = try await identity("student:ada")
        let seal = try await sealJSON(definition, signedBy: parties.founders)
        let contexts = vault.createdContexts

        var cell = try await startFresh(definition)
        _ = try await cell.set(keypath: OrganizationVaultCellContract.genesis, value: genesisPayload(seal), requester: owner)
        let student = try await identity("student:ada")
        try await issueRole(to: student, approvedBy: [founder], in: cell, as: owner)
        try await requestStop(on: cell, as: nodeOwner, reason: "Stoppet av drift etter varsel.")
        cell = try await restartVault(definition)
        try await requestResume(on: cell, as: nodeOwner)
        cell = try await restartVault(definition, now: FixtureGroup.afterGenesis)
        XCTAssertEqual(vault.createdContexts, contexts, "no identity was made on the way")
        XCTAssertEqual(storage.storedUUIDs, [cell.uuid])

        // Refused starts leave the file where it is.
        let atRest = try XCTUnwrap(storage.storedBytes(uuid: cell.uuid))
        let renamed = try makeDefinition(parties) { $0.displayName = "En annen gruppe" }
        _ = try await restartVault(renamed)
        try await assertRestartThrows(.softwareKeyNotAllowed, try makeDefinition(parties, keyCustody: .nonExportableRequired))
        storage.isUnavailable = true
        try await boot()
        let registration = try await host.registerVault(definition, plan: .restore(uuid: cell.uuid))
        XCTAssertEqual(registration.refusal, .cellStorageUnavailable)
        storage.isUnavailable = false
        XCTAssertEqual(storage.storedBytes(uuid: cell.uuid), atRest)
        XCTAssertEqual(storage.storedUUIDs, [cell.uuid])
        XCTAssertEqual(vault.createdContexts, contexts)
    }

    /// A refusal the host holds against a group is the vault's answer, and
    /// the first one stays.
    func testARefusalTheHostHoldsAgainstTheGroupIsTheVaultsAnswer() async throws {
        let parties = try await makeParties()
        let owner = parties.cellOwner
        let founder = try XCTUnwrap(parties.founders.first)
        let definition = try makeDefinition(parties)
        let cell = try await startFresh(definition)
        try await createGroup(in: cell, definition: definition, parties: parties)

        try host.refuse(definition.anchor, .ledgerInvalid)
        try host.refuse(definition.anchor, .vaultUnreachable)
        let state = try await vaultState(cell, as: owner)
        assertRefused(state, .ledgerInvalid)
        let roleValue = ValueType.object(try rolePayload(subject: founder, proposer: founder))
        await assertVaultError(.notReady(.ledgerInvalid), "propose in a group the host refuses") {
            try await cell.set(keypath: OrganizationVaultCellContract.propose, value: roleValue, requester: owner)
        }
        await assertVaultError(.notReady(.ledgerInvalid), "ledger of a group the host refuses") {
            try await cell.get(keypath: OrganizationVaultCellContract.ledger, requester: owner)
        }
        // It can still be stopped.
        try await requestStop(on: cell, as: nodeOwner, reason: "Stoppet av drift etter varsel.")
        XCTAssertNotNil(cell.stopRecord)
    }
}
