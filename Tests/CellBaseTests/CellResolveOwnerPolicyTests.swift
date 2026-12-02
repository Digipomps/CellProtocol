// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@_spi(Testing) @testable import CellBase
import Foundation
#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif

/// The owner policy is stored on the named resolve. `.strict` must never
/// create an identity, never replace the owner and never unregister or delete
/// a cell because its owner differs. The default keeps the earlier behaviour.
final class CellResolveOwnerPolicyTests: XCTestCase {
    private var previousVault: IdentityVaultProtocol?
    private var previousResolver: CellResolverProtocol?
    private var previousDocumentRootPath: String?
    private var previousTypedCellUtility: TypedCellUtility?
    private var previousGlobalTypedCellUtility: TypedCellProtocol?
    private var temporaryRoots: [URL] = []

    override func setUp() {
        super.setUp()
        previousVault = CellBase.defaultIdentityVault
        previousResolver = CellBase.defaultCellResolver
        previousDocumentRootPath = CellBase.documentRootPath
        previousGlobalTypedCellUtility = CellBase.typedCellUtility
        previousTypedCellUtility = CellResolver.sharedInstance.tcUtility
        CellBase.defaultIdentityVault = MockIdentityVault()
        CellBase.defaultCellResolver = CellResolver.sharedInstance
    }

    override func tearDown() {
        CellBase.defaultIdentityVault = previousVault
        CellBase.defaultCellResolver = previousResolver
        CellBase.documentRootPath = previousDocumentRootPath
        CellBase.typedCellUtility = previousGlobalTypedCellUtility
        CellResolver.sharedInstance.tcUtility = previousTypedCellUtility
        for root in temporaryRoots {
            try? FileManager.default.removeItem(at: root)
        }
        temporaryRoots.removeAll()
        super.tearDown()
    }

    // MARK: - Site 1: identity creation at registration

    func testStrictRegistrationWithMistypedContextMintsNothing() async throws {
        let resolver = CellResolver.sharedInstance
        await resolver.resetRuntimeStateForTesting()
        let vault = try XCTUnwrap(CellBase.defaultIdentityVault)
        let name = "StrictMistyped-\(UUID().uuidString)"
        let mistypedContext = "strict-owner-mistpyed-\(UUID().uuidString)"

        do {
            try await resolver.addCellResolve(
                name: name,
                cellScope: .scaffoldUnique,
                identityDomain: mistypedContext,
                ownerPolicy: .strict,
                type: GeneralCell.self
            )
            XCTFail("A strict resolve must not register for an unknown identity context")
        } catch let error as CellResolveOwnerPolicyError {
            XCTAssertEqual(error, .ownerIdentityNotFound(identityDomain: mistypedContext))
        }

        let minted = await vault.identity(for: mistypedContext, makeNewIfNotFound: false)
        XCTAssertNil(minted, "Strict registration must not create an identity")
        let storedPolicy = await resolver.resolveOwnerPolicy(named: name)
        XCTAssertNil(storedPolicy, "A refused registration must not leave a resolve behind")
    }

    func testStrictRegistrationUsesExistingVaultIdentity() async throws {
        let resolver = CellResolver.sharedInstance
        await resolver.resetRuntimeStateForTesting()
        let vault = try XCTUnwrap(CellBase.defaultIdentityVault)
        let context = "strict-existing-\(UUID().uuidString)"
        let existingIdentity = await vault.identity(for: context, makeNewIfNotFound: true)
        let existing = try XCTUnwrap(existingIdentity)
        let name = "StrictExisting-\(UUID().uuidString)"

        try await resolver.addCellResolve(
            name: name,
            cellScope: .scaffoldUnique,
            identityDomain: context,
            ownerPolicy: .strict,
            type: GeneralCell.self
        )

        let resolve = await resolver.auditor.loadNamedResolve(name)
        XCTAssertEqual(resolve?.ownerPolicy, .strict)
        XCTAssertEqual(resolve?.owner.uuid, existing.uuid)
    }

    func testDefaultRegistrationStillCreatesTheIdentity() async throws {
        let resolver = CellResolver.sharedInstance
        await resolver.resetRuntimeStateForTesting()
        let vault = try XCTUnwrap(CellBase.defaultIdentityVault)
        let context = "default-created-\(UUID().uuidString)"
        let name = "DefaultCreated-\(UUID().uuidString)"

        try await resolver.addCellResolve(
            name: name,
            cellScope: .scaffoldUnique,
            identityDomain: context,
            type: GeneralCell.self
        )

        let created = await vault.identity(for: context, makeNewIfNotFound: false)
        XCTAssertNotNil(created, "The default policy keeps creating the owner identity")
        let storedPolicy = await resolver.resolveOwnerPolicy(named: name)
        XCTAssertEqual(storedPolicy, .vaultManaged)
    }

    func testExplicitOwnerRegistrationDoesNotReadTheDefaultVault() async throws {
        let resolver = CellResolver.sharedInstance
        await resolver.resetRuntimeStateForTesting()
        let ownerVault = MockIdentityVault()
        let context = "explicit-owner-\(UUID().uuidString)"
        let explicitIdentity = await ownerVault.identity(for: context, makeNewIfNotFound: true)
        let owner = try XCTUnwrap(explicitIdentity)
        let name = "ExplicitOwner-\(UUID().uuidString)"

        // No default vault at all: the vault-reading initialiser would throw.
        CellBase.defaultIdentityVault = nil
        try await resolver.addCellResolve(
            name: name,
            cellScope: .scaffoldUnique,
            identityDomain: context,
            owner: owner,
            type: GeneralCell.self
        )

        let resolve = await resolver.auditor.loadNamedResolve(name)
        XCTAssertEqual(resolve?.ownerPolicy, .strict)
        XCTAssertEqual(resolve?.owner.uuid, owner.uuid)

        let cell = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: owner)
        let general = try XCTUnwrap(cell as? GeneralCell)
        XCTAssertEqual(general.storedOwnerIdentity.uuid, owner.uuid)
    }

    // MARK: - Site 2: live cell with another owner

    func testStrictOwnerDriftRefusesLiveCellAndKeepsItRegistered() async throws {
        let resolver = CellResolver.sharedInstance
        await resolver.resetRuntimeStateForTesting()
        let (owner, other) = try await makeOwnerAndOther(prefix: "live-strict")
        let name = "LiveStrict-\(UUID().uuidString)"
        try await resolver.addCellResolve(
            name: name,
            cellScope: .scaffoldUnique,
            identityDomain: "live-strict-owner",
            owner: owner,
            ownerPolicy: .strict,
            type: GeneralCell.self
        )
        let drifted = await GeneralCell(owner: other)
        drifted.cellScope = .scaffoldUnique
        try await resolver.registerNamedEmitCell(name: name, emitCell: drifted, scope: .scaffoldUnique, identity: other)

        for _ in 0..<2 {
            do {
                _ = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: owner)
                XCTFail("A strict resolve must refuse a live cell owned by someone else")
            } catch let error as CellResolveOwnerPolicyError {
                XCTAssertEqual(error, .ownerMismatch(endpoint: name))
            }
        }

        let mappedUUID = await resolver.cellUUID(for: name)
        XCTAssertEqual(mappedUUID, drifted.uuid, "The live cell must stay registered under its name")
        let live = await resolver.auditor.loadCellInstance(forEndpoint: name)
        XCTAssertEqual(live?.uuid, drifted.uuid)
        let resolve = await resolver.auditor.loadNamedResolve(name)
        XCTAssertEqual(resolve?.owner.uuid, owner.uuid, "The resolve owner must not be replaced")
    }

    func testDefaultOwnerDriftStillReplacesLiveCell() async throws {
        let resolver = CellResolver.sharedInstance
        await resolver.resetRuntimeStateForTesting()
        let (owner, other) = try await makeOwnerAndOther(prefix: "live-default")
        let name = "LiveDefault-\(UUID().uuidString)"
        try await resolver.addCellResolve(
            name: name,
            cellScope: .scaffoldUnique,
            identityDomain: "live-default-owner",
            type: GeneralCell.self
        )
        let drifted = await GeneralCell(owner: other)
        drifted.cellScope = .scaffoldUnique
        try await resolver.registerNamedEmitCell(name: name, emitCell: drifted, scope: .scaffoldUnique, identity: other)

        let replacement = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: owner)
        XCTAssertNotEqual(replacement.uuid, drifted.uuid, "The default policy keeps recreating the cell for the resolve owner")
        let general = try XCTUnwrap(replacement as? GeneralCell)
        XCTAssertEqual(general.storedOwnerIdentity.uuid, owner.uuid)
    }

    // MARK: - Site 3: stored cell with another owner

    func testStrictOwnerDriftRefusesStoredCellAndDeletesNothing() async throws {
        let resolver = CellResolver.sharedInstance
        await resolver.resetRuntimeStateForTesting()
        resolver.tcUtility = TypedCellUtility(storage: OwnerPolicyTestCellStorage())
        let (owner, other) = try await makeOwnerAndOther(prefix: "stored-strict")
        let name = "StoredStrict-\(UUID().uuidString)"
        try await resolver.addCellResolve(
            name: name,
            cellScope: .scaffoldUnique,
            persistency: .persistant,
            identityDomain: "stored-strict-owner",
            owner: owner,
            ownerPolicy: .strict,
            type: GeneralCell.self
        )
        let stored = try await makeStoredDriftedCell(named: name, owner: other, resolver: resolver)

        for _ in 0..<2 {
            do {
                _ = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: owner)
                XCTFail("A strict resolve must refuse a stored cell owned by someone else")
            } catch let error as CellResolveOwnerPolicyError {
                XCTAssertEqual(error, .ownerMismatch(endpoint: name))
            }
        }

        for file in stored.files {
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "Stored data must not be deleted: \(file.lastPathComponent)")
        }
        let mappedUUID = await resolver.cellUUID(for: name)
        XCTAssertEqual(mappedUUID, stored.cell.uuid, "The name must stay mapped to the stored cell")
        let live = await resolver.auditor.loadCellInstance(forEndpoint: name)
        XCTAssertNil(live, "The refused cell must not be left live under the name")
    }

    func testDefaultOwnerDriftStillDeletesStoredCell() async throws {
        let resolver = CellResolver.sharedInstance
        await resolver.resetRuntimeStateForTesting()
        resolver.tcUtility = TypedCellUtility(storage: OwnerPolicyTestCellStorage())
        let (owner, other) = try await makeOwnerAndOther(prefix: "stored-default")
        let name = "StoredDefault-\(UUID().uuidString)"
        try await resolver.addCellResolve(
            name: name,
            cellScope: .scaffoldUnique,
            persistency: .persistant,
            identityDomain: "stored-default-owner",
            type: GeneralCell.self
        )
        let stored = try await makeStoredDriftedCell(named: name, owner: other, resolver: resolver)

        let replacement = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: owner)

        XCTAssertNotEqual(replacement.uuid, stored.cell.uuid)
        for file in stored.files {
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "The default policy keeps deleting drifted stored data")
        }
    }

    // MARK: - Strict comparison: signing key, cell type, unreadable owner

    func testStrictRefusesLiveCellWithOwnerUUIDButAnotherSigningKey() async throws {
        let resolver = CellResolver.sharedInstance
        await resolver.resetRuntimeStateForTesting()
        let (owner, _) = try await makeOwnerAndOther(prefix: "live-rekeyed")
        let twin = try await makeRekeyedTwin(of: owner)
        let name = "LiveRekeyed-\(UUID().uuidString)"
        try await resolver.addCellResolve(
            name: name,
            cellScope: .scaffoldUnique,
            identityDomain: "live-rekeyed-owner",
            owner: owner,
            type: GeneralCell.self
        )
        let drifted = await GeneralCell(owner: twin)
        drifted.cellScope = .scaffoldUnique
        try await resolver.registerNamedEmitCell(name: name, emitCell: drifted, scope: .scaffoldUnique, identity: twin)

        await assertOwnerMismatch(resolver, reference: name, name: name, requester: owner,
                                  "Same owner UUID with another signing key is not the resolve owner")
        let mappedUUID = await resolver.cellUUID(for: name)
        XCTAssertEqual(mappedUUID, drifted.uuid)
    }

    func testStrictRefusesStoredCellWithOwnerUUIDButAnotherSigningKey() async throws {
        let resolver = CellResolver.sharedInstance
        await resolver.resetRuntimeStateForTesting()
        resolver.tcUtility = TypedCellUtility(storage: OwnerPolicyTestCellStorage())
        let (owner, _) = try await makeOwnerAndOther(prefix: "stored-rekeyed")
        let twin = try await makeRekeyedTwin(of: owner)
        let name = "StoredRekeyed-\(UUID().uuidString)"
        try await resolver.addCellResolve(
            name: name,
            cellScope: .scaffoldUnique,
            persistency: .persistant,
            identityDomain: "stored-rekeyed-owner",
            owner: owner,
            type: GeneralCell.self
        )
        let stored = try await makeStoredDriftedCell(named: name, owner: twin, resolver: resolver)

        await assertOwnerMismatch(resolver, reference: name, name: name, requester: owner,
                                  "A stored cell with the owner UUID and another signing key must be refused")
        for file in stored.files {
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        }
        let mappedUUID = await resolver.cellUUID(for: name)
        XCTAssertEqual(mappedUUID, stored.cell.uuid)
    }

    func testStrictRefusesLiveCellThatIsNotAGeneralCell() async throws {
        let resolver = CellResolver.sharedInstance
        await resolver.resetRuntimeStateForTesting()
        let (owner, other) = try await makeOwnerAndOther(prefix: "live-foreign-type")
        let name = "LiveForeignType-\(UUID().uuidString)"
        try await resolver.addCellResolve(
            name: name,
            cellScope: .scaffoldUnique,
            identityDomain: "live-foreign-type-owner",
            owner: owner,
            type: GeneralCell.self
        )
        let drifted = TestEmitCell(owner: other, uuid: UUID().uuidString)
        drifted.cellScope = .scaffoldUnique
        try await resolver.registerNamedEmitCell(name: name, emitCell: drifted, scope: .scaffoldUnique, identity: other)

        await assertOwnerMismatch(resolver, reference: name, name: name, requester: owner,
                                  "The owner of a cell that is not a GeneralCell must be compared too")
        let mappedUUID = await resolver.cellUUID(for: name)
        XCTAssertEqual(mappedUUID, drifted.uuid)
    }

    func testStrictRefusesLiveCellWhoseOwnerCannotBeRead() async throws {
        let resolver = CellResolver.sharedInstance
        await resolver.resetRuntimeStateForTesting()
        let (owner, _) = try await makeOwnerAndOther(prefix: "live-unreadable")
        let name = "LiveUnreadable-\(UUID().uuidString)"
        try await resolver.addCellResolve(
            name: name,
            cellScope: .scaffoldUnique,
            identityDomain: "live-unreadable-owner",
            owner: owner,
            type: GeneralCell.self
        )
        // Even a cell that would report the right owner is refused when the
        // owner cannot be read: strict does not guess.
        let unreadable = OwnerPolicyUnreadableOwnerCell(wrapping: TestEmitCell(owner: owner, uuid: UUID().uuidString))
        try await resolver.registerNamedEmitCell(name: name, emitCell: unreadable, scope: .scaffoldUnique, identity: owner)

        await assertOwnerMismatch(resolver, reference: name, name: name, requester: owner,
                                  "An unreadable owner must fail closed under strict")
    }

    func testStrictServesMatchingCellsOfAnyTypeByNameAndUUID() async throws {
        let resolver = CellResolver.sharedInstance
        await resolver.resetRuntimeStateForTesting()
        resolver.tcUtility = TypedCellUtility(storage: OwnerPolicyTestCellStorage())
        let (owner, _) = try await makeOwnerAndOther(prefix: "strict-match")

        let liveName = "StrictMatchLive-\(UUID().uuidString)"
        try await resolver.addCellResolve(
            name: liveName,
            cellScope: .scaffoldUnique,
            identityDomain: "strict-match-owner",
            owner: owner,
            type: GeneralCell.self
        )
        let liveCell = TestEmitCell(owner: owner, uuid: UUID().uuidString)
        liveCell.cellScope = .scaffoldUnique
        try await resolver.registerNamedEmitCell(name: liveName, emitCell: liveCell, scope: .scaffoldUnique, identity: owner)
        let liveByName = try await resolver.cellAtEndpoint(endpoint: "cell:///\(liveName)", requester: owner)
        XCTAssertEqual(liveByName.uuid, liveCell.uuid)
        let liveByUUID = try await resolver.cellAtEndpoint(endpoint: "cell:///\(liveCell.uuid)", requester: owner)
        XCTAssertEqual(liveByUUID.uuid, liveCell.uuid)

        let storedName = "StrictMatchStored-\(UUID().uuidString)"
        try await resolver.addCellResolve(
            name: storedName,
            cellScope: .scaffoldUnique,
            persistency: .persistant,
            identityDomain: "strict-match-owner",
            owner: owner,
            type: GeneralCell.self
        )
        let stored = try await makeStoredDriftedCell(named: storedName, owner: owner, resolver: resolver)
        let storedByUUID = try await resolver.cellAtEndpoint(endpoint: "cell:///\(stored.cell.uuid)", requester: owner)
        XCTAssertEqual(storedByUUID.uuid, stored.cell.uuid)
        await resolver.auditor.evictCellInstance(uuid: stored.cell.uuid)
        let storedByName = try await resolver.cellAtEndpoint(endpoint: "cell:///\(storedName)", requester: owner)
        XCTAssertEqual(storedByName.uuid, stored.cell.uuid)
    }

    func testStrictRegistrationRefusesAnOwnerWithoutSigningKey() async throws {
        let resolver = CellResolver.sharedInstance
        await resolver.resetRuntimeStateForTesting()
        let keyless = Identity(UUID().uuidString, displayName: "keyless", identityVault: nil)
        let name = "StrictKeyless-\(UUID().uuidString)"

        do {
            try await resolver.addCellResolve(
                name: name,
                cellScope: .scaffoldUnique,
                identityDomain: "strict-keyless",
                owner: keyless,
                type: GeneralCell.self
            )
            XCTFail("A strict resolve needs an owner whose signing key can be compared")
        } catch let error as CellResolveOwnerPolicyError {
            XCTAssertEqual(error, .ownerSigningKeyMissing(identityDomain: "strict-keyless"))
        }
        let storedPolicy = await resolver.resolveOwnerPolicy(named: name)
        XCTAssertNil(storedPolicy)

        // The default policy keeps accepting such an owner.
        try await resolver.addCellResolve(
            name: name,
            cellScope: .scaffoldUnique,
            identityDomain: "strict-keyless",
            owner: keyless,
            ownerPolicy: .vaultManaged,
            type: GeneralCell.self
        )
    }

    // MARK: - Strict refusal when the cell is addressed by its UUID

    func testStrictRefusesLiveCellAddressedByUUID() async throws {
        let resolver = CellResolver.sharedInstance
        await resolver.resetRuntimeStateForTesting()
        let (owner, other) = try await makeOwnerAndOther(prefix: "live-uuid")
        let name = "LiveByUUID-\(UUID().uuidString)"
        try await resolver.addCellResolve(
            name: name,
            cellScope: .scaffoldUnique,
            identityDomain: "live-uuid-owner",
            lifecyclePolicy: CellLifecyclePolicy(memoryTTL: 3600),
            owner: owner,
            type: GeneralCell.self
        )
        let drifted = await GeneralCell(owner: other)
        drifted.cellScope = .scaffoldUnique
        try await resolver.auditor.registerReference(drifted, endpoint: name)

        await assertOwnerMismatch(resolver, reference: drifted.uuid, name: name, requester: owner,
                                  "A live cell refused by name must be refused by UUID too")
        let tracking = await resolver.legacyLifecycleTrackingStateForTesting(uuid: drifted.uuid)
        XCTAssertFalse(tracking.memory, "A refused cell must not be lifecycle-tracked under the strict resolve")
        let live = await resolver.auditor.loadCellInstance(forUUID: drifted.uuid)
        XCTAssertEqual(live?.uuid, drifted.uuid, "The refused live cell is left alone")
    }

    func testStrictRefusesStoredCellAddressedByUUID() async throws {
        let resolver = CellResolver.sharedInstance
        await resolver.resetRuntimeStateForTesting()
        resolver.tcUtility = TypedCellUtility(storage: OwnerPolicyTestCellStorage())
        let (owner, other) = try await makeOwnerAndOther(prefix: "stored-uuid")
        let name = "StoredByUUID-\(UUID().uuidString)"
        try await resolver.addCellResolve(
            name: name,
            cellScope: .scaffoldUnique,
            persistency: .persistant,
            identityDomain: "stored-uuid-owner",
            owner: owner,
            type: GeneralCell.self
        )
        let stored = try await makeStoredDriftedCell(named: name, owner: other, resolver: resolver)

        // By name first, then by UUID: the refusal by name must not leave
        // anything behind that the UUID lookup could pick up.
        await assertOwnerMismatch(resolver, reference: name, name: name, requester: owner,
                                  "A stored cell owned by someone else must be refused by name")
        await assertOwnerMismatch(resolver, reference: stored.cell.uuid, name: name, requester: owner,
                                  "A stored cell refused by name must be refused by UUID too")
        let live = await resolver.auditor.loadCellInstance(forUUID: stored.cell.uuid)
        XCTAssertNil(live, "The refused cell must not be registered")
        for file in stored.files {
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        }
    }

    // MARK: - Strict stored refusal leaves no trace

    func testStrictStoredRefusalRunsNoReadinessAndArmsNoLifecycle() async throws {
        let resolver = CellResolver.sharedInstance
        await resolver.resetRuntimeStateForTesting()
        resolver.tcUtility = TypedCellUtility(storage: OwnerPolicyTestCellStorage())
        let (owner, other) = try await makeOwnerAndOther(prefix: "stored-trace")
        let name = "StoredTrace-\(UUID().uuidString)"
        try await resolver.addCellResolve(
            name: name,
            cellScope: .scaffoldUnique,
            persistency: .persistant,
            identityDomain: "stored-trace-owner",
            lifecyclePolicy: CellLifecyclePolicy(
                memoryTTL: 3600,
                persistedDataTTL: 3600,
                persistedDataExpiryAction: .deletePersistedData
            ),
            owner: owner,
            type: OwnerPolicyBindingCountingCell.self
        )
        let foreign = await OwnerPolicyBindingCountingCell(owner: other)
        let stored = try await makeStoredDriftedCell(named: name, owner: other, resolver: resolver, cell: foreign)
        let installsBefore = OwnerPolicyBindingCountingCell.installs.value(for: foreign.uuid)
        XCTAssertEqual(installsBefore, 0, "The fixture must not be runtime-ready before the lookup")

        for reference in [name, stored.cell.uuid, name] {
            await assertOwnerMismatch(resolver, reference: reference, name: name, requester: owner,
                                      "A stored cell owned by someone else must be refused (\(reference))")
        }

        let installsAfter = OwnerPolicyBindingCountingCell.installs.value(for: foreign.uuid)
        XCTAssertEqual(installsAfter, 0, "A refused cell must not be made runtime-ready")
        let tracking = await resolver.legacyLifecycleTrackingStateForTesting(uuid: foreign.uuid)
        XCTAssertFalse(tracking.persisted, "A refused cell must not get a persisted-data TTL that could delete it")
        XCTAssertFalse(tracking.memory, "A refused cell must not be lifecycle-tracked")
        let live = await resolver.auditor.loadCellInstance(forUUID: foreign.uuid)
        XCTAssertNil(live, "A refused cell must never be registered as an instance")
        for file in stored.files {
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        }

        // The same fixture is made ready and tracked when the owner matches,
        // so the assertions above are not vacuous.
        let matchingName = "StoredTraceMatch-\(UUID().uuidString)"
        try await resolver.addCellResolve(
            name: matchingName,
            cellScope: .scaffoldUnique,
            persistency: .persistant,
            identityDomain: "stored-trace-owner",
            lifecyclePolicy: CellLifecyclePolicy(persistedDataTTL: 3600),
            owner: owner,
            type: GeneralCell.self
        )
        let matching = await OwnerPolicyBindingCountingCell(owner: owner)
        _ = try await makeStoredDriftedCell(named: matchingName, owner: owner, resolver: resolver, cell: matching)
        _ = try await resolver.cellAtEndpoint(endpoint: "cell:///\(matchingName)", requester: owner)
        XCTAssertEqual(OwnerPolicyBindingCountingCell.installs.value(for: matching.uuid), 1)
        let matchingTracking = await resolver.legacyLifecycleTrackingStateForTesting(uuid: matching.uuid)
        XCTAssertTrue(matchingTracking.persisted)
    }

    // MARK: - Site 4: refresh from the current vault

    func testRefreshFromCurrentVaultLeavesStrictResolvesAlone() async throws {
        let resolver = CellResolver.sharedInstance
        await resolver.resetRuntimeStateForTesting()
        let firstVault = try XCTUnwrap(CellBase.defaultIdentityVault)
        let strictContext = "refresh-strict-\(UUID().uuidString)"
        let explicitContext = "refresh-explicit-\(UUID().uuidString)"
        let managedContext = "refresh-managed-\(UUID().uuidString)"
        let strictIdentity = await firstVault.identity(for: strictContext, makeNewIfNotFound: true)
        let strictOwner = try XCTUnwrap(strictIdentity)
        let explicitIdentity = await firstVault.identity(for: "refresh-explicit-source", makeNewIfNotFound: true)
        let explicitOwner = try XCTUnwrap(explicitIdentity)
        let strictName = "RefreshStrict-\(UUID().uuidString)"
        let explicitName = "RefreshExplicit-\(UUID().uuidString)"
        let managedName = "RefreshManaged-\(UUID().uuidString)"

        try await resolver.addCellResolve(
            name: strictName,
            cellScope: .scaffoldUnique,
            identityDomain: strictContext,
            ownerPolicy: .strict,
            type: GeneralCell.self
        )
        try await resolver.addCellResolve(
            name: explicitName,
            cellScope: .scaffoldUnique,
            identityDomain: explicitContext,
            owner: explicitOwner,
            type: GeneralCell.self
        )
        try await resolver.addCellResolve(
            name: managedName,
            cellScope: .scaffoldUnique,
            identityDomain: managedContext,
            type: GeneralCell.self
        )
        let managedBefore = await resolver.auditor.loadNamedResolve(managedName)?.owner

        // A different vault that knows none of the contexts, with ids that
        // cannot collide with the first vault's.
        let secondVault = MockIdentityVault()
        for index in 0..<8 {
            _ = await secondVault.identity(for: "refresh-padding-\(index)", makeNewIfNotFound: true)
        }
        CellBase.defaultIdentityVault = secondVault
        await resolver.refreshNamedResolveOwnersFromCurrentVault()

        let strictAfter = await resolver.auditor.loadNamedResolve(strictName)?.owner
        XCTAssertEqual(strictAfter?.uuid, strictOwner.uuid, "A strict resolve keeps its owner")
        let explicitAfter = await resolver.auditor.loadNamedResolve(explicitName)?.owner
        XCTAssertEqual(explicitAfter?.uuid, explicitOwner.uuid, "An explicit strict owner is not replaced")
        let mintedStrict = await secondVault.identity(for: strictContext, makeNewIfNotFound: false)
        XCTAssertNil(mintedStrict, "Refresh must not create an identity for a strict resolve")
        let mintedExplicit = await secondVault.identity(for: explicitContext, makeNewIfNotFound: false)
        XCTAssertNil(mintedExplicit, "Refresh must not create an identity for a strict resolve")

        let managedAfter = await resolver.auditor.loadNamedResolve(managedName)?.owner
        let managedInSecondVault = await secondVault.identity(for: managedContext, makeNewIfNotFound: false)
        XCTAssertNotNil(managedInSecondVault, "The default policy keeps creating the identity on refresh")
        XCTAssertEqual(managedAfter?.uuid, managedInSecondVault?.uuid)
        XCTAssertNotEqual(managedAfter?.uuid, managedBefore?.uuid, "The default policy keeps following the current vault")
    }

    // MARK: - Helpers

    private func makeOwnerAndOther(prefix: String) async throws -> (owner: Identity, other: Identity) {
        let vault = try XCTUnwrap(CellBase.defaultIdentityVault)
        let ownerIdentity = await vault.identity(for: "\(prefix)-owner", makeNewIfNotFound: true)
        let otherIdentity = await vault.identity(for: "\(prefix)-other", makeNewIfNotFound: true)
        return (try XCTUnwrap(ownerIdentity), try XCTUnwrap(otherIdentity))
    }

    /// Leaves a scaffold-unique cell owned by `owner` mapped to `name`, not
    /// in memory, loadable from "storage", with files where the resolver's
    /// delete would look for them.
    private func makeStoredDriftedCell(
        named name: String,
        owner: Identity,
        resolver: CellResolver,
        cell preparedCell: GeneralCell? = nil
    ) async throws -> (cell: GeneralCell, files: [URL]) {
        let cell: GeneralCell
        if let preparedCell {
            cell = preparedCell
        } else {
            cell = await GeneralCell(owner: owner)
        }
        cell.cellScope = .scaffoldUnique
        cell.persistancy = .persistant

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("owner-policy-\(UUID().uuidString)", isDirectory: true)
        temporaryRoots.append(root)
        let directories = [
            root.appendingPathComponent(cell.uuid, isDirectory: true),
            root.appendingPathComponent("CellsContainer", isDirectory: true)
                .appendingPathComponent(cell.uuid, isDirectory: true)
        ]
        var files: [URL] = []
        for directory in directories {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = directory.appendingPathComponent("typedCell.json")
            try Data("stored".utf8).write(to: file)
            files.append(file)
        }
        CellBase.documentRootPath = root.path
        CellBase.typedCellUtility = OwnerPolicyFixedCellUtility(cell: cell)

        // Only the name mapping is installed, straight in the auditor: the
        // cell is not made runtime-ready and not lifecycle-tracked here, so
        // a test can tell whether a later lookup does either.
        try await resolver.auditor.registerReference(cell, endpoint: name)
        await resolver.auditor.evictCellInstance(uuid: cell.uuid)
        let live = await resolver.auditor.loadCellInstance(forEndpoint: name)
        XCTAssertNil(live)
        return (cell, files)
    }

    /// An identity with `identity`'s UUID and a different signing key.
    private func makeRekeyedTwin(of identity: Identity) async throws -> Identity {
        let otherVault = MockIdentityVault()
        var twin = Identity(identity.uuid, displayName: "rekeyed-twin", identityVault: nil)
        await otherVault.addIdentity(identity: &twin, for: "rekeyed-twin")
        XCTAssertEqual(twin.uuid, identity.uuid)
        let twinFingerprint = try XCTUnwrap(twin.signingPublicKeyFingerprint)
        XCTAssertNotEqual(twinFingerprint, identity.signingPublicKeyFingerprint)
        return twin
    }

    private func assertOwnerMismatch(
        _ resolver: CellResolver,
        reference: String,
        name: String,
        requester: Identity,
        _ message: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await resolver.cellAtEndpoint(endpoint: "cell:///\(reference)", requester: requester)
            XCTFail(message, file: file, line: line)
        } catch let error as CellResolveOwnerPolicyError {
            XCTAssertEqual(error, .ownerMismatch(endpoint: name), file: file, line: line)
        } catch {
            XCTFail("\(message): unexpected error \(error)", file: file, line: line)
        }
    }
}

/// Counts runtime-binding installation per cell UUID.
private final class OwnerPolicyInstallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]

    func increment(for uuid: String) {
        lock.lock()
        counts[uuid, default: 0] += 1
        lock.unlock()
    }

    func value(for uuid: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return counts[uuid] ?? 0
    }
}

private final class OwnerPolicyBindingCountingCell: GeneralCell {
    static let installs = OwnerPolicyInstallCounter()

    override func installCellRuntimeBindingsForAccess() async throws {
        Self.installs.increment(for: uuid)
    }
}

/// A cell that is not a `GeneralCell` and whose owner cannot be read.
private final class OwnerPolicyUnreadableOwnerCell: Emit {
    enum OwnerError: Error {
        case unreadable
    }

    private let wrapped: TestEmitCell

    init(wrapping wrapped: TestEmitCell) {
        self.wrapped = wrapped
        wrapped.cellScope = .scaffoldUnique
    }

    var uuid: String { wrapped.uuid }
    var identityDomain: String { wrapped.identityDomain }
    var agreementTemplate: Agreement {
        get { wrapped.agreementTemplate }
        set { wrapped.agreementTemplate = newValue }
    }
    var cellScope: CellUsageScope {
        get { wrapped.cellScope }
        set { wrapped.cellScope = newValue }
    }
    var persistancy: Persistancy {
        get { wrapped.persistancy }
        set { wrapped.persistancy = newValue }
    }

    func flow(requester: Identity) async throws -> AnyPublisher<FlowElement, Error> {
        try await wrapped.flow(requester: requester)
    }
    func admit(context: ConnectContext) async -> ConnectState { await wrapped.admit(context: context) }
    func close(requester: Identity) { wrapped.close(requester: requester) }
    func addAgreement(_ contract: Agreement, for identity: Identity) async throws -> AgreementState {
        try await wrapped.addAgreement(contract, for: identity)
    }
    func advertise(for requester: Identity) async throws -> AnyCell { await wrapped.advertise(for: requester) }
    func state(requester: Identity) async throws -> ValueType { try await wrapped.state(requester: requester) }
    func getOwner(requester: Identity) async throws -> Identity { throw OwnerError.unreadable }
    func getEmitterWithUUID(_ uuid: String, requester: Identity) async -> Emit? {
        uuid == self.uuid ? self : nil
    }
}

private final class OwnerPolicyFixedCellUtility: TypedCellProtocol {
    private let cell: Emit?

    init(cell: Emit) {
        self.cell = cell
    }

    required init(storage: CellStorage) {
        cell = nil
    }

    func loadTypedEmitCell(with uuid: String) -> Emit? {
        cell?.uuid == uuid ? cell : nil
    }

    func loadTypedEmitCell(at path: String) -> Emit? {
        cell
    }

    func storeAsTypedCell(cellName: String, cell: Codable, uuid: String) {}

    func storeAsTypedCell(
        cellName: String,
        cell: Codable,
        uuid: String,
        options: CellStorageWriteOptions
    ) {}
}

private struct OwnerPolicyTestCellStorage: CellStorage {
    enum StorageError: Error {
        case unavailable
    }

    func loadEmitCell(with uuid: String, decoder: CellJSONCoder) throws -> Emit {
        throw StorageError.unavailable
    }

    func loadEmitCell(at path: String, decoder: CellJSONCoder) throws -> Emit {
        throw StorageError.unavailable
    }

    func storeCell(cellName: String, cell: Codable, uuid: String) throws {}
}
