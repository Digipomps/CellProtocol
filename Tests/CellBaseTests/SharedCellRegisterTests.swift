// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
@_spi(Testing) @testable import CellBase

/// A shared name and the Cell stored under it cannot come apart. Creating the
/// two is one operation, and a name whose Cell cannot be found is an error,
/// never a reason to hand out a new, empty Cell.
final class SharedCellRegisterTests: XCTestCase {
    private let resolver = CellResolver.sharedInstance
    private let vault = MockIdentityVault()
    private let domain = "shared-register-scaffold"
    private var previousVault: IdentityVaultProtocol?
    private var previousResolver: CellResolverProtocol?
    private var previousDocumentRootPath: String?
    private var previousTypedCellUtility: TypedCellUtility?
    private var previousGlobalTypedCellUtility: TypedCellProtocol?
    private var root: URL!

    override func setUp() async throws {
        try await super.setUp()
        previousVault = CellBase.defaultIdentityVault
        previousResolver = CellBase.defaultCellResolver
        previousDocumentRootPath = CellBase.documentRootPath
        previousTypedCellUtility = resolver.tcUtility
        previousGlobalTypedCellUtility = CellBase.typedCellUtility
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("shared-register-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        CellBase.defaultIdentityVault = vault
        CellBase.defaultCellResolver = resolver
        CellBase.documentRootPath = root.path
        await resolver.resetRuntimeStateForTesting()
        useStorage(PlainFileCellStorage(root: root))
    }

    override func tearDown() async throws {
        await resolver.resetRuntimeStateForTesting()
        CellBase.defaultIdentityVault = previousVault
        CellBase.defaultCellResolver = previousResolver
        CellBase.documentRootPath = previousDocumentRootPath
        resolver.tcUtility = previousTypedCellUtility
        CellBase.typedCellUtility = previousGlobalTypedCellUtility
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    // MARK: Name and data stay together

    func testStoredCellIsFoundAfterRestartWithoutHostRestore() async throws {
        let (name, owner, first) = try await createSharedCell()
        try await restart(name)
        let again = try await resolve(name, owner)
        XCTAssertEqual(again.uuid, first.uuid)
        XCTAssertFalse(again === first, "loaded from disk, not from memory")
        XCTAssertEqual(try storedCellCount(), 1)
    }

    func testMissingStoredCellIsAnErrorNotANewCell() async throws {
        let (name, owner, first) = try await createSharedCell()
        try await restart(name)
        try FileManager.default.removeItem(at: root.appendingPathComponent(first.uuid))
        await assertUnavailable(name, owner)
        let mapped = await resolver.cellUUID(for: name)
        XCTAssertEqual(mapped, first.uuid, "the name is kept so the Cell can be recovered")
        XCTAssertEqual(try storedCellCount(), 0)
    }

    func testFailedWriteFailsCreationAndLeavesNoName() async throws {
        let owner = try await provision(domain)
        let name = uniqueName()
        useStorage(PlainFileCellStorage(root: root, failsWrites: true))
        try await register(name)
        await assertUnavailable(name, owner)
        let mapped = await resolver.cellUUID(for: name)
        XCTAssertNil(mapped)
        XCTAssertFalse(FileManager.default.fileExists(atPath: registerURL.path))

        useStorage(PlainFileCellStorage(root: root))
        _ = try await resolve(name, owner)
        XCTAssertEqual(try storedCellCount(), 1)
    }

    func testUnsavedNameFailsCreationAndLeavesNoData() async throws {
        let owner = try await provision(domain)
        let name = uniqueName()
        // The register's directory cannot be created: a file is in the way.
        let blocker = root.appendingPathComponent("blocked")
        try Data().write(to: blocker)
        CellBase.documentRootPath = blocker.path
        try await register(name)
        await assertUnavailable(name, owner)
        let mapped = await resolver.cellUUID(for: name)
        XCTAssertNil(mapped)
    }

    func testUnreadableRegisterRefusesNewCellsAndIsKept() async throws {
        let owner = try await provision(domain)
        let name = uniqueName()
        try Data("not json".utf8).write(to: registerURL)
        try await restart(name)
        await assertUnavailable(name, owner)
        XCTAssertEqual(try Data(contentsOf: registerURL), Data("not json".utf8))
    }

    func testMissingRegisterIsAnErrorWhenTheHostRequiresIt() async throws {
        let owner = try await provision(domain)
        let name = uniqueName()
        try await register(name)
        await resolver.requireSharedCellRegister(true)
        await assertUnavailable(name, owner)
        XCTAssertEqual(try storedCellCount(), 0)

        try await resolver.provisionSharedCellRegister()
        let created = try await resolve(name, owner)
        try await restart(name)
        await resolver.requireSharedCellRegister(true)
        let again = try await resolve(name, owner)
        XCTAssertEqual(again.uuid, created.uuid)
    }

    func testEphemeralSharedCellIsStillRecreatedAndNotRecorded() async throws {
        let owner = try await provision(domain)
        let name = uniqueName()
        try await register(name, persistency: .ephemeral)
        let first = try await resolve(name, owner)
        await resolver.resetRuntimeStateForTesting()
        try await register(name, persistency: .ephemeral)
        let second = try await resolve(name, owner)
        XCTAssertNotEqual(first.uuid, second.uuid)
        XCTAssertFalse(FileManager.default.fileExists(atPath: registerURL.path))
    }

    // MARK: Concurrency

    func testConcurrentFirstRequestsCreateOneCell() async throws {
        let owner = try await provision(domain)
        let name = uniqueName()
        try await register(name)
        let cells = try await resolveConcurrently(name, owner)
        XCTAssertEqual(Set(cells.map(\.uuid)).count, 1)
        XCTAssertEqual(try storedCellCount(), 1)
        XCTAssertEqual(try storedNames(), [name: cells[0].uuid])
    }

    func testConcurrentLoadsAfterRestartShareOneInstance() async throws {
        let (name, owner, _) = try await createSharedCell()
        try await restart(name)
        let cells = try await resolveConcurrently(name, owner)
        XCTAssertEqual(Set(cells.map { ObjectIdentifier($0) }).count, 1, "two live copies would overwrite each other")
    }

    // MARK: Nobody can take a name over

    func testHostTableCannotRemoveOrMoveAStoredName() async throws {
        let (name, owner, first) = try await createSharedCell()
        await resolver.setNamedCells([:], requester: owner)
        await resolver.setNamedCells([name: UUID().uuidString], requester: owner)
        try await restart(name)
        await resolver.setNamedCells([name: UUID().uuidString], requester: owner)
        let again = try await resolve(name, owner)
        XCTAssertEqual(again.uuid, first.uuid)
        XCTAssertEqual(try storedNames(), [name: first.uuid])
    }

    func testAnotherCellCannotBeRegisteredUnderAStoredName() async throws {
        let (name, owner, first) = try await createSharedCell()
        try await restart(name)
        let other = await GeneralCell(owner: owner)
        do {
            try await resolver.registerNamedEmitCell(name: name, emitCell: other, scope: .scaffoldUnique, identity: owner)
            XCTFail("the name belongs to a stored Cell")
        } catch CellSetupError.persistedCellUnavailable {}
        let again = try await resolve(name, owner)
        XCTAssertEqual(again.uuid, first.uuid)
    }

    func testCellMadeByTheHostIsStoredTogetherWithItsName() async throws {
        let owner = try await provision(domain)
        let name = uniqueName()
        try await register(name)
        let made = await GeneralCell(owner: owner)
        try await resolver.registerNamedEmitCell(name: name, emitCell: made, scope: .scaffoldUnique, identity: owner)
        try await restart(name)
        let again = try await resolve(name, owner)
        XCTAssertEqual(again.uuid, made.uuid)
    }

    func testHostNamesAreAdoptedWhenTheResolveIsRegisteredLater() async throws {
        let (name, owner, first) = try await createSharedCell()
        try FileManager.default.removeItem(at: registerURL)
        await resolver.resetRuntimeStateForTesting()
        useStorage(PlainFileCellStorage(root: root))
        await resolver.setNamedCells([name: first.uuid], requester: owner)
        try await register(name)
        XCTAssertEqual(try storedNames(), [name: first.uuid])
        let again = try await resolve(name, owner)
        XCTAssertEqual(again.uuid, first.uuid)
    }

    func testLookupByUUIDDoesNotEnterTheNameTable() async throws {
        let (name, owner, first) = try await createSharedCell()
        try await restart(name)
        _ = try await resolve(first.uuid, owner)
        let names = await resolver.namedCells(requester: owner)
        XCTAssertEqual(names, [name: first.uuid])
    }

    func testUnloadingFromMemoryKeepsTheName() async throws {
        let (name, owner, first) = try await createSharedCell()
        await resolver.unregisterEmitCell(uuid: first.uuid)
        let again = try await resolve(name, owner)
        XCTAssertEqual(again.uuid, first.uuid)
    }

    // MARK: One live Cell when an owner and its members open it at the same time

    func testConcurrentColdOpenGivesOwnerAndMembersTheSameInstance() async throws {
        let (name, owner, members, uuid) = try await createCellWithMembers()
        let requests = [(name, owner), (uuid, owner), (uuid, members[0]), (uuid, members[1])]
        let loads = ColdLoadProbeCell.Loads(expected: requests.count)
        ColdLoadProbeCell.loads = loads
        defer { ColdLoadProbeCell.loads = nil }

        let opening = requests.map { reference, requester in
            Task { try await self.resolve(reference, requester) }
        }
        await loads.waitUntilAllHaveArrived()
        await loads.release()

        let live = try await opening[0].value
        for other in opening.dropFirst() {
            let cell = try await other.value
            XCTAssertTrue(cell === live, "one stored Cell, one live copy")
        }
    }

    // Access is decided by the live Cell. A copy read from disk before the owner
    // removed the member must not let that member in afterwards.
    func testMemberRemovedWhileItsColdLoadIsRunningIsRefused() async throws {
        try await assertRemovedMemberIsRefused(unloadingBeforeRelease: false)
    }

    // The owner's Cell is stored and unloaded again before the slow load is done.
    // The old copy must then not become the live Cell.
    func testOldCopyIsReadAgainWhenTheCellWasUnloadedMeanwhile() async throws {
        try await assertRemovedMemberIsRefused(unloadingBeforeRelease: true)
    }

    private func assertRemovedMemberIsRefused(unloadingBeforeRelease: Bool) async throws {
        let (_, owner, members, uuid) = try await createCellWithMembers()
        let loads = ColdLoadProbeCell.Loads(expected: 1)
        ColdLoadProbeCell.loads = loads
        defer { ColdLoadProbeCell.loads = nil }

        let late = Task { try await self.resolve(uuid, members[0]) }
        await loads.waitUntilAllHaveArrived()
        let live = try await resolve(uuid, owner)
        await (live as? GeneralCell)?.removeMember(member: members[0], requester: owner)
        if unloadingBeforeRelease { await resolver.auditor.evictCellInstance(uuid: uuid) }
        await loads.release()

        await assertRefused { try await late.value }
        await assertRefused { try await self.resolve(uuid, members[0]) }
        let other = try await resolve(uuid, members[1])
        XCTAssertEqual(other.uuid, uuid, "the other member keeps its access")
    }

    // MARK: A removal outlives the process

    func testRemovedMemberStaysRemovedAfterRestart() async throws {
        let (name, owner, members, uuid) = try await createCellWithMembers()
        let live = try await resolve(uuid, owner)
        await (live as? GeneralCell)?.removeMember(member: members[0], requester: owner)

        try await restartOwned(name)
        await assertRefused { try await self.resolve(uuid, members[0]) }
        let other = try await resolve(uuid, members[1])
        XCTAssertEqual(other.uuid, uuid, "the other member keeps its access")
    }

    func testOlderSaveCannotUndoARemoval() async throws {
        let (name, owner, members, uuid) = try await createCellWithMembers()
        let resolved = try await resolve(uuid, owner)
        let live = try XCTUnwrap(resolved as? GeneralCell)
        let storage = LateFirstWriteStorage(root: root)
        useStorage(storage)

        let olderSave = Task.detached { [resolver] in await resolver.persistCellSnapshot(live) }
        for await _ in storage.firstIsEncoded {}
        await live.removeMember(member: members[0], requester: owner)
        let saved = await olderSave.value
        XCTAssertTrue(saved)

        try await restartOwned(name)
        await assertRefused { try await self.resolve(uuid, members[0]) }
        let other = try await resolve(uuid, members[1])
        XCTAssertEqual(other.uuid, uuid, "the other member keeps its access")
    }

    func testOwnerIsToldWhenARemovalIsNotStoredAndCanTryAgain() async throws {
        let (name, owner, members, uuid) = try await createCellWithMembers()
        let live = try await resolve(uuid, owner)
        useStorage(PlainFileCellStorage(root: root, failsWrites: true))
        let removal = "removeMember.\(members[0].uuid)"
        do {
            _ = try await (live as? GeneralCell)?.set(keypath: removal, value: .bool(true), requester: owner)
            XCTFail("the owner must be told that the removal is not stored")
        } catch CellSetupError.persistedCellUnavailable {}
        await assertRefused { try await self.resolve(uuid, members[0]) }

        useStorage(PlainFileCellStorage(root: root))
        _ = try await (live as? GeneralCell)?.set(keypath: removal, value: .bool(true), requester: owner)
        try await restartOwned(name)
        await assertRefused { try await self.resolve(uuid, members[0]) }
    }

    func testUnloadedCopyDoesNotOverwriteNewerData() async throws {
        let (_, owner, members, uuid) = try await createCellWithMembers()
        let resolved = try await resolve(uuid, owner)
        let old = try XCTUnwrap(resolved as? GeneralCell)
        await resolver.auditor.evictCellInstance(uuid: uuid)
        let file = root.appendingPathComponent(uuid).appendingPathComponent("typedCell.json")
        let before = try Data(contentsOf: file)
        do {
            _ = try await old.set(keypath: "removeMember.\(members[0].uuid)", value: .bool(true), requester: owner)
            XCTFail("a copy that is no longer live cannot store the removal, and must say so")
        } catch CellSetupError.persistedCellUnavailable {}
        XCTAssertEqual(try Data(contentsOf: file), before)
    }

    // The Cell was unloaded while someone still held it, and then read again.
    // The old instance must not write over what the owner did in the new one.
    func testReplacedInstanceCannotOverwriteTheOwnersLastChange() async throws {
        let (name, owner, members, uuid) = try await createCellWithMembers()
        let firstResolved = try await resolve(uuid, owner)
        let first = try XCTUnwrap(firstResolved as? ColdLoadProbeCell)
        await resolver.auditor.evictCellInstance(uuid: uuid)
        let secondResolved = try await resolve(uuid, owner)
        let second = try XCTUnwrap(secondResolved as? ColdLoadProbeCell)
        XCTAssertFalse(first === second)
        second.note = "the owner's last change"
        await second.removeMember(member: members[0], requester: owner)

        first.note = "old"
        let overwrote = await resolver.persistCellSnapshot(first)
        XCTAssertFalse(overwrote)
        resolver.tcUtility?.storeAsTypedCell(cellName: "ColdLoadProbeCell", cell: first, uuid: uuid)

        // Nor may it become live again once the new one is unloaded too.
        await resolver.auditor.evictCellInstance(uuid: uuid)
        do {
            try await resolver.auditor.registerPersonalReference(first, endpoint: name, identity: owner)
            XCTFail("a replaced instance became live again")
        } catch ResolverAuditor.AuditorError.outdatedInstance {}

        try await restartOwned(name)
        let restored = try await resolve(uuid, owner)
        XCTAssertEqual((restored as? ColdLoadProbeCell)?.note, "the owner's last change")
        await assertRefused { try await self.resolve(uuid, members[0]) }
    }

    // A host can read a Cell itself and hand it to the resolver later.
    func testCopyReadBeforeTheLastWriteCannotBecomeLive() async throws {
        let (name, owner, members, uuid) = try await createCellWithMembers()
        guard case .loaded(let old) = await resolver.loadTypedEmitCellResult(with: uuid) else {
            return XCTFail("the Cell is on disk")
        }
        let resolved = try await resolve(uuid, owner)
        await (resolved as? GeneralCell)?.removeMember(member: members[0], requester: owner)
        await resolver.auditor.evictCellInstance(uuid: uuid)

        do {
            try await resolver.registerNamedEmitCell(
                name: name, emitCell: old, scope: .identityUnique, identity: owner)
            XCTFail("an outdated copy became live")
        } catch ResolverAuditor.AuditorError.outdatedInstance {}
        do {
            try await resolver.auditor.registerPersistedNamedReference(old, endpoint: uniqueName())
            XCTFail("an outdated copy became live")
        } catch ResolverAuditor.AuditorError.outdatedInstance {}
        await assertRefused { try await self.resolve(uuid, members[0]) }
    }

    func testUnstoredSignedRevocationCanBePresentedAgain() async throws {
        try await assertSignedRevocationCanBeRepeatedUntilStored(isOrdinarySave: false)
    }

    func testOrdinarySaveSettlesAnUnstoredRevocation() async throws {
        try await assertSignedRevocationCanBeRepeatedUntilStored(isOrdinarySave: true)
    }

    private func assertSignedRevocationCanBeRepeatedUntilStored(isOrdinarySave: Bool) async throws {
        let (name, owner, _, uuid) = try await createCellWithMembers()
        let resolved = try await resolve(uuid, owner)
        let live = try XCTUnwrap(resolved as? GeneralCell)
        let (guest, revocation) = try await admitGuest(to: live, owner: owner)

        useStorage(PlainFileCellStorage(root: root, failsWrites: true))
        let unstored = await live.acceptExternallySignedRevocation(revocation)
        XCTAssertFalse(unstored, "a revocation that is not stored must not be confirmed")
        await assertRefused { try await self.resolve(uuid, guest) }

        useStorage(PlainFileCellStorage(root: root))
        let stored = await (isOrdinarySave
            ? resolver.persistCellSnapshot(live)
            : live.acceptExternallySignedRevocation(revocation))
        XCTAssertTrue(stored)
        let replay = await live.acceptExternallySignedRevocation(revocation)
        XCTAssertFalse(replay)
        try await restartOwned(name)
        await assertRefused { try await self.resolve(uuid, guest) }
    }

    private func admitGuest(to live: GeneralCell, owner: Identity, label: String = "guest") async throws -> (Identity, ContractRevocation) {
        let guest = try await provision(label)
        var conditions: [any Condition] = []
        if ColdLoadProbeCell.hasInvitations {
            try await live.invite(guest, expiresAt: nil, requester: owner)
            conditions = [GeneralCell.groupInvitationCondition]
        }
        live.agreementTemplate.conditions = conditions
        let agreement = Agreement(owner: owner.publicIdentitySnapshot())
        agreement.state = .signed
        agreement.signatories = [owner.publicIdentitySnapshot(), guest.publicIdentitySnapshot()]
        agreement.conditions = conditions
        agreement.grants = [Grant(keypath: "shared", permission: "r---")]
        agreement.duration = 600
        let contract = try await Contract.signed(
            agreement: agreement, issuer: owner, subject: guest.publicIdentitySnapshot(),
            domain: live.identityDomain, issuedAt: Date(), targetCellUUID: live.uuid)
        let admission = await live.acceptExternallySignedAgreement(contract, for: guest)
        XCTAssertEqual(admission, .signed)
        let admittedIsStored = await resolver.persistCellSnapshot(live)
        XCTAssertTrue(admittedIsStored)
        let revocation = try await ContractRevocation.signed(contract: contract, owner: owner)
        return (guest, revocation)
    }

    // The save had begun when the owner withdrew access, but had not read the
    // members yet. It therefore stores the withdrawal.
    func testSaveThatIncludesALaterRevocationSettlesIt() async throws {
        let (name, owner, _, uuid) = try await createCellWithMembers()
        let resolved = try await resolve(uuid, owner)
        let live = try XCTUnwrap(resolved as? GeneralCell)
        let (guest, revocation) = try await admitGuest(to: live, owner: owner)

        let storage = OnlyFirstWriteStorage(root: root)
        ColdLoadProbeCell.membershipChanged = { storage.encodeFirst() }
        defer { ColdLoadProbeCell.membershipChanged = nil }
        useStorage(storage)
        let resolver = self.resolver
        let save = Task { await resolver.persistCellSnapshot(live) }
        for await _ in storage.firstHasBegun { break }
        let isRevoked = await live.acceptExternallySignedRevocation(revocation)
        let isSaved = await save.value
        XCTAssertTrue(isSaved)
        XCTAssertTrue(isRevoked, "it is on disk, although its own write failed")
        let replay = await live.acceptExternallySignedRevocation(revocation)
        XCTAssertFalse(replay)

        try await restartOwned(name)
        await assertRefused { try await self.resolve(uuid, guest) }
    }

    func testWithdrawalNotedAfterTheWriteThatIncludedItIsStored() {
        var unstored = UnstoredWithdrawals()
        unstored.writeBegins()
        unstored.didEncode(revision: 2)
        unstored.writeEnds(succeeded: true)
        unstored.note(.contract("first"), revision: 1)
        XCTAssertFalse(unstored.contains(.contract("first")))
        unstored.note(.contract("later"), revision: 3)
        XCTAssertTrue(unstored.contains(.contract("later")))
    }

    // Two copies read after a restart, before any of them became live.
    func testSecondCopyCannotSaveOverTheFirst() async throws {
        let owner = try await provision(domain)
        let original = await ColdLoadProbeCell(owner: owner)
        original.persistancy = .persistant
        try await registerOwned(uniqueName())
        resolver.tcUtility?.storeAsTypedCell(cellName: "ColdLoadProbeCell", cell: original, uuid: original.uuid)
        func read() async throws -> ColdLoadProbeCell {
            guard case .loaded(let cell) = await resolver.loadTypedEmitCellResult(with: original.uuid) else {
                throw CellSetupError.persistedCellUnavailable
            }
            return try XCTUnwrap(cell as? ColdLoadProbeCell)
        }
        let older = try await read(), newer = try await read()
        newer.note = "new"
        let isSaved = await resolver.persistCellSnapshot(newer)
        XCTAssertTrue(isSaved)
        let overwrote = await resolver.persistCellSnapshot(older)
        XCTAssertFalse(overwrote)
        let isSavedAgain = await resolver.persistCellSnapshot(newer)
        XCTAssertTrue(isSavedAgain)
        let stored = try await read()
        XCTAssertEqual(stored.note, "new")
    }

    func testOnlyTheUnstoredInvitationCanBeRevokedAgain() async throws {
        ColdLoadProbeCell.hasInvitations = true
        defer { ColdLoadProbeCell.hasInvitations = false }
        let (name, owner, _, uuid) = try await createCellWithMembers()
        let resolved = try await resolve(uuid, owner)
        let live = try XCTUnwrap(resolved as? GeneralCell)
        let guest = try await provision("guest")
        let invitation = try await live.invite(guest, expiresAt: nil, requester: owner)
        let invitationIsStored = await resolver.persistCellSnapshot(live)
        XCTAssertTrue(invitationIsStored)
        let (_, revocation) = try await admitGuest(to: live, owner: owner, label: "other guest")

        useStorage(PlainFileCellStorage(root: root, failsWrites: true))
        do {
            try await live.revokeInvitation(id: invitation.id, requester: owner)
            XCTFail("the owner must be told that the withdrawal is not stored")
        } catch CellSetupError.persistedCellUnavailable {}
        let isRevoked = await live.acceptExternallySignedRevocation(revocation)
        XCTAssertFalse(isRevoked)
        useStorage(PlainFileCellStorage(root: root))
        do {
            try await live.revokeInvitation(id: UUID().uuidString, requester: owner)
            XCTFail("an unknown invitation is not a retry")
        } catch FlowError.denied {}
        do {
            try await live.revokeInvitation(id: revocation.contractUUID, requester: owner)
            XCTFail("an unstored contract revocation is not an invitation")
        } catch FlowError.denied {}
        try await live.revokeInvitation(id: invitation.id, requester: owner)

        try await restartOwned(name)
        let restored = try await resolve(uuid, owner)
        let invitations = await (restored as? GeneralCell)?.currentAuthorizationSnapshot().group?.invitations
        XCTAssertEqual(invitations?.count, 0)
    }

    // MARK: Removal on request

    func testOnlyCellOwnerOrScaffoldOwnerCanRemoveAName() async throws {
        let (name, cellOwner, first) = try await createSharedCell()
        let stranger = try await provision("stranger")
        await assertRefusedRemoval(name, stranger)
        XCTAssertEqual(try storedNames(), [name: first.uuid])

        try await resolver.removeSharedCellName(name, requester: cellOwner)
        XCTAssertEqual(try storedNames(), [:])
        XCTAssertEqual(try storedCellCount(), 1, "removing a name does not delete the owner's data")
    }

    func testScaffoldOwnerCanRemoveANameWhoseCellIsMissing() async throws {
        let (name, cellOwner, first) = try await createSharedCell()
        let scaffoldOwner = try await provision("scaffold-owner")
        try await restart(name)
        try await resolver.setScaffoldOwner(scaffoldOwner)
        try FileManager.default.removeItem(at: root.appendingPathComponent(first.uuid))
        await assertRefusedRemoval(name, cellOwner)
        try await resolver.removeSharedCellName(name, requester: scaffoldOwner)
        let fresh = try await resolve(name, cellOwner)
        XCTAssertNotEqual(fresh.uuid, first.uuid)
    }

    func testScaffoldOwnerIsSetOnceAndGuardsTheNameTable() async throws {
        let scaffoldOwner = try await provision("scaffold-owner")
        let stranger = try await provision("stranger")
        try await resolver.setScaffoldOwner(scaffoldOwner)
        try await resolver.setScaffoldOwner(scaffoldOwner)
        do {
            try await resolver.setScaffoldOwner(stranger)
            XCTFail("the scaffold owner cannot be replaced")
        } catch CellSetupError.ownerAuthorityUnavailable {}

        await resolver.setNamedCells(["Injected": UUID().uuidString], requester: stranger)
        var names = await resolver.namedCells(requester: scaffoldOwner)
        XCTAssertEqual(names, [:])
        await resolver.setNamedCells(["Restored": "cell"], requester: scaffoldOwner)
        names = await resolver.namedCells(requester: scaffoldOwner)
        XCTAssertEqual(names, ["Restored": "cell"])
    }

    func testCellDeletedByItsOwnLifetimeReleasesItsName() async throws {
        let owner = try await provision(domain)
        let name = uniqueName()
        try await register(name, lifecyclePolicy: CellLifecyclePolicy(
            memoryTTL: nil, persistedDataTTL: 0.2, persistedDataExpiryAction: .deletePersistedData
        ))
        let first = try await resolve(name, owner)
        try await Task.sleep(nanoseconds: 400_000_000)
        await resolver.performLifecycleSweepNow()
        // The resolver's own periodic sweep may have taken the expiry just before
        // this one and still be deleting. Exactly one of them deletes; wait for it.
        let deadline = Date().addingTimeInterval(10)
        while try !storedNames().isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(first.uuid).path))
        XCTAssertEqual(try storedNames(), [:])
        let next = try await resolve(name, owner)
        XCTAssertNotEqual(next.uuid, first.uuid)
    }

    // MARK: Helpers

    private var registerURL: URL { root.appendingPathComponent(ResolverAuditor.sharedRegisterFileName) }
    private func uniqueName() -> String { "Shared-\(UUID().uuidString)-hub" }

    private func useStorage(_ storage: CellStorage) {
        let utility = TypedCellUtility(storage: storage)
        resolver.tcUtility = utility
        CellBase.typedCellUtility = utility
    }

    private func provision(_ context: String) async throws -> Identity {
        let identity = await vault.identity(for: context, makeNewIfNotFound: true)
        return try XCTUnwrap(identity)
    }

    private func register(
        _ name: String,
        persistency: Persistancy = .persistant,
        lifecyclePolicy: CellLifecyclePolicy? = nil
    ) async throws {
        try await resolver.addCellResolve(
            name: name,
            cellScope: .scaffoldUnique,
            persistency: persistency,
            identityDomain: domain,
            lifecyclePolicy: lifecyclePolicy,
            type: GeneralCell.self
        )
    }

    private func createSharedCell() async throws -> (String, Identity, Emit) {
        let owner = try await provision(domain)
        let name = uniqueName()
        try await register(name)
        return (name, owner, try await resolve(name, owner))
    }

    /// A stored Cell with an owner and two members, and nothing left in memory.
    private func createCellWithMembers() async throws -> (String, Identity, [Identity], String) {
        let owner = try await provision(domain)
        let members = [try await provision("member-a"), try await provision("member-b")]
        let name = uniqueName()
        try await registerOwned(name)
        let resolved = try await resolve(name, owner)
        let cell = try XCTUnwrap(resolved as? ColdLoadProbeCell)
        cell.agreementTemplate.addGrant("r---", for: "shared")
        for member in members {
            let agreement = Agreement(owner: owner)
            agreement.addGrant("r---", for: "shared")
            let admission = await cell.addAgreement(agreement, for: member, authorizedBy: owner)
            XCTAssertEqual(admission, .signed)
        }
        let stored = await resolver.persistCellSnapshot(cell)
        XCTAssertTrue(stored)
        try await restartOwned(name)
        return (name, owner, members, cell.uuid)
    }

    private func registerOwned(_ name: String) async throws {
        try await resolver.addCellResolve(name: name, cellScope: .identityUnique, persistency: .persistant,
                                          identityDomain: domain, type: ColdLoadProbeCell.self)
    }

    private func restartOwned(_ name: String) async throws {
        await resolver.resetRuntimeStateForTesting()
        useStorage(PlainFileCellStorage(root: root))
        try await registerOwned(name)
    }

    /// Memory is gone and the host restores nothing. Only the disk remains.
    private func restart(_ name: String) async throws {
        await resolver.resetRuntimeStateForTesting()
        useStorage(PlainFileCellStorage(root: root))
        try await register(name)
    }

    private func resolve(_ reference: String, _ requester: Identity) async throws -> Emit {
        try await resolver.cellAtEndpoint(endpoint: "cell:///\(reference)", requester: requester)
    }

    private func resolveConcurrently(_ name: String, _ requester: Identity) async throws -> [Emit] {
        try await withThrowingTaskGroup(of: Emit.self) { group in
            for _ in 0..<12 {
                group.addTask { try await self.resolve(name, requester) }
            }
            return try await group.reduce(into: [Emit]()) { $0.append($1) }
        }
    }

    private func assertUnavailable(_ name: String, _ requester: Identity, line: UInt = #line) async {
        do {
            _ = try await resolve(name, requester)
            XCTFail("expected an error, not a new Cell", line: line)
        } catch CellSetupError.persistedCellUnavailable {
        } catch {
            XCTFail("unexpected error \(error)", line: line)
        }
    }

    private func assertRefused(line: UInt = #line, _ open: () async throws -> Emit) async {
        do {
            _ = try await open()
            XCTFail("a removed member must not get the Cell", line: line)
        } catch CellSetupError.ownerAuthorityUnavailable {
        } catch {
            XCTFail("unexpected error \(error)", line: line)
        }
    }

    private func assertRefusedRemoval(_ name: String, _ requester: Identity, line: UInt = #line) async {
        do {
            try await resolver.removeSharedCellName(name, requester: requester)
            XCTFail("removal must be refused", line: line)
        } catch CellSetupError.ownerAuthorityUnavailable {
        } catch {
            XCTFail("unexpected error \(error)", line: line)
        }
    }

    private func storedNames() throws -> [String: String] {
        try JSONDecoder().decode([String: String].self, from: Data(contentsOf: registerURL))
    }

    private func storedCellCount() throws -> Int {
        try FileManager.default.contentsOfDirectory(atPath: root.path)
            .filter { UUID(uuidString: $0) != nil }.count
    }
}

/// Holds cold loads until the test lets them go on.
private final class ColdLoadProbeCell: GeneralCell {
    actor Loads {
        private let expected: Int
        private var arrived = 0
        private var isReleased = false
        private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []
        private var held: [CheckedContinuation<Void, Never>] = []

        /// Holds the first `expected` loads. Later loads pass.
        init(expected: Int) { self.expected = expected }

        func arrive() async {
            arrived += 1
            guard arrived <= expected, !isReleased else { return }
            if arrived == expected {
                arrivalWaiters.forEach { $0.resume() }
                arrivalWaiters.removeAll()
            }
            await withCheckedContinuation { held.append($0) }
        }

        func waitUntilAllHaveArrived() async {
            guard arrived < expected else { return }
            await withCheckedContinuation { arrivalWaiters.append($0) }
        }

        func release() {
            isReleased = true
            held.forEach { $0.resume() }
            held.removeAll()
        }
    }

    static var loads: Loads?
    static var hasInvitations = false
    static var membershipChanged: (() -> Void)?

    private enum CodingKeys: String, CodingKey { case note }
    var note = ""

    required init(owner: Identity) async { await super.init(owner: owner) }

    required init(from decoder: Decoder) throws {
        note = try decoder.container(keyedBy: CodingKeys.self).decode(String.self, forKey: .note)
        try super.init(from: decoder)
    }

    override func encode(to encoder: Encoder) throws {
        try super.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(note, forKey: .note)
    }

    override func didChangeAuthorizationMembership() async { Self.membershipChanged?() }

    override func installCellRuntimeBindingsForAccess() async throws {
        await Self.loads?.arrive()
        if Self.hasInvitations { try await enableGroupInvitations() }
    }
}

/// Holds the first write before it is encoded. Every later write fails.
private final class OnlyFirstWriteStorage: CellStorage {
    private let files: PlainFileCellStorage
    private let lock = NSLock()
    private var writes = 0
    private let mayEncode = DispatchSemaphore(value: 0)
    let firstHasBegun: AsyncStream<Void>
    private let begun: AsyncStream<Void>.Continuation

    init(root: URL) {
        files = PlainFileCellStorage(root: root)
        (firstHasBegun, begun) = AsyncStream.makeStream()
    }

    func encodeFirst() { mayEncode.signal() }

    func loadEmitCell(with uuid: String, decoder: CellJSONCoder) throws -> Emit {
        try files.loadEmitCell(with: uuid, decoder: decoder)
    }

    func loadEmitCell(at path: String, decoder: CellJSONCoder) throws -> Emit {
        try files.loadEmitCell(at: path, decoder: decoder)
    }

    func storeCell(cellName: String, cell: Codable, uuid: String) throws {
        let isFirst = lock.withLock { writes += 1; return writes == 1 }
        guard isFirst else { throw CocoaError(.fileWriteOutOfSpace) }
        begun.yield()
        _ = mayEncode.wait(timeout: .now() + 10)
        // CellScaffold writes on a thread of its own, for a larger stack.
        var result: Result<Void, Error>?
        let isDone = DispatchSemaphore(value: 0)
        Thread {
            result = Result { try self.files.storeCell(cellName: cellName, cell: cell, uuid: uuid) }
            isDone.signal()
        }.start()
        isDone.wait()
        try result?.get()
    }
}

/// Encodes the first Cell, and writes it only when a later write is done or has
/// had time to be done.
private final class LateFirstWriteStorage: CellStorage {
    private let files: PlainFileCellStorage
    private let lock = NSLock()
    private var writes = 0
    private let laterWriteIsDone = DispatchSemaphore(value: 0)
    let firstIsEncoded: AsyncStream<Void>
    private let encoded: AsyncStream<Void>.Continuation

    init(root: URL) {
        files = PlainFileCellStorage(root: root)
        (firstIsEncoded, encoded) = AsyncStream.makeStream()
    }

    func loadEmitCell(with uuid: String, decoder: CellJSONCoder) throws -> Emit {
        try files.loadEmitCell(with: uuid, decoder: decoder)
    }

    func loadEmitCell(at path: String, decoder: CellJSONCoder) throws -> Emit {
        try files.loadEmitCell(at: path, decoder: decoder)
    }

    func storeCell(cellName: String, cell: Codable, uuid: String) throws {
        let data = try CellJSONCoder.encodeCell(cellClassName: cellName, cell: cell)
        let isFirst = lock.withLock { writes += 1; return writes == 1 }
        if isFirst {
            encoded.finish()
            _ = laterWriteIsDone.wait(timeout: .now() + 1)
        }
        try files.write(data, uuid: uuid)
        if !isFirst { laterWriteIsDone.signal() }
    }
}

/// Cells as plain JSON files: `<root>/<uuid>/typedCell.json`.
private struct PlainFileCellStorage: CellStorage {
    enum StorageError: Error { case writeFailed, undecodable }
    let root: URL
    var failsWrites = false

    func loadEmitCell(with uuid: String, decoder: CellJSONCoder) throws -> Emit {
        let data = try Data(contentsOf: root.appendingPathComponent(uuid).appendingPathComponent("typedCell.json"))
        guard let cell = try decoder.decodeEmitCell(from: data) else { throw StorageError.undecodable }
        return cell
    }

    func loadEmitCell(at path: String, decoder: CellJSONCoder) throws -> Emit {
        try loadEmitCell(with: path, decoder: decoder)
    }

    func storeCell(cellName: String, cell: Codable, uuid: String) throws {
        guard failsWrites == false else { throw StorageError.writeFailed }
        try write(CellJSONCoder.encodeCell(cellClassName: cellName, cell: cell), uuid: uuid)
    }

    func write(_ data: Data, uuid: String) throws {
        let directory = root.appendingPathComponent(uuid)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: directory.appendingPathComponent("typedCell.json"), options: [.atomic])
    }
}
