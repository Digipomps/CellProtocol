// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@_spi(Testing) @testable import CellBase
import Foundation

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
        resolver: CellResolver
    ) async throws -> (cell: GeneralCell, files: [URL]) {
        let cell = await GeneralCell(owner: owner)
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

        try await resolver.registerNamedEmitCell(name: name, emitCell: cell, scope: .scaffoldUnique, identity: owner)
        await resolver.auditor.evictCellInstance(uuid: cell.uuid)
        let live = await resolver.auditor.loadCellInstance(forEndpoint: name)
        XCTAssertNil(live)
        return (cell, files)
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
