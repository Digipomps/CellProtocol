// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
@_spi(Testing) @testable import CellBase

/// Guards the ownership rule for shared Cells: the Identity that is `owner` in
/// the Cell is ground truth. The resolver never deletes, replaces or hides a
/// stored Cell because the vault returns another Identity for the resolve's
/// domain. See Docs/Incidents/2026-12-22-resolver-slettet-celledata.md.
final class SharedCellOwnershipTests: XCTestCase {
    private let resolver = CellResolver.sharedInstance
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
        previousGlobalTypedCellUtility = CellBase.typedCellUtility
        previousTypedCellUtility = resolver.tcUtility
        CellBase.defaultIdentityVault = MockIdentityVault()
        CellBase.defaultCellResolver = resolver
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("shared-cell-ownership-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        CellBase.documentRootPath = root.path
        await resolver.resetRuntimeStateForTesting()
    }

    override func tearDown() async throws {
        await resolver.resetRuntimeStateForTesting()
        CellBase.defaultIdentityVault = previousVault
        CellBase.defaultCellResolver = previousResolver
        CellBase.documentRootPath = previousDocumentRootPath
        CellBase.typedCellUtility = previousGlobalTypedCellUtility
        resolver.tcUtility = previousTypedCellUtility
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    func testStoredCellOwnedByAnotherIdentityIsKeptAndReturned() async throws {
        let cellOwner = try await provision("hosted-cell-owner")
        let scaffold = try await provision("scaffold-domain")
        XCTAssertNotEqual(cellOwner.uuid, scaffold.uuid)
        let name = "HostedHub-\(UUID().uuidString)"
        let (cell, data) = try await storeCell(owner: cellOwner)
        try await register(name, domain: "scaffold-domain")
        await resolver.setNamedCells([name: cell.uuid], requester: scaffold)

        let resolved = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: scaffold)

        XCTAssertEqual(resolved.uuid, cell.uuid)
        XCTAssertTrue(FileManager.default.fileExists(atPath: data.path))
        let owner = try await (resolved as? GeneralCell)?.getOwner(requester: cellOwner)
        XCTAssertEqual(owner?.uuid, cellOwner.uuid)
        let mapped = await resolver.cellUUID(for: name)
        XCTAssertEqual(mapped, cell.uuid)
    }

    func testLiveCellOwnedByAnotherIdentityIsNotReplaced() async throws {
        let cellOwner = try await provision("hosted-cell-owner")
        let scaffold = try await provision("scaffold-domain")
        let name = "LiveHub-\(UUID().uuidString)"
        try await register(name, domain: "scaffold-domain")
        let cell = await GeneralCell(owner: cellOwner)
        cell.cellScope = .scaffoldUnique
        try await resolver.registerNamedEmitCell(
            name: name, emitCell: cell, scope: .scaffoldUnique, identity: cellOwner
        )

        let resolved = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: scaffold)

        XCTAssertTrue(resolved === cell)
    }

    func testStoredCellSurvivesVaultChangeAfterRegistration() async throws {
        let owner = try await provision("scaffold-domain")
        let name = "VaultChangeHub-\(UUID().uuidString)"
        let (cell, data) = try await storeCell(owner: owner)
        try await register(name, domain: "scaffold-domain")
        await resolver.setNamedCells([name: cell.uuid], requester: owner)

        let nextVault = MockIdentityVault()
        // MockIdentityVault numbers UUIDs from 1; use up the first one.
        _ = await nextVault.identity(for: "someone-else", makeNewIfNotFound: true)
        CellBase.defaultIdentityVault = nextVault
        let next = try await provision("scaffold-domain")
        XCTAssertNotEqual(next.uuid, owner.uuid)

        let resolved = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: next)

        XCTAssertEqual(resolved.uuid, cell.uuid)
        XCTAssertTrue(FileManager.default.fileExists(atPath: data.path))
    }

    func testRegistrationCreatesNoIdentity() async throws {
        let vault = try XCTUnwrap(CellBase.defaultIdentityVault)
        try await register("Unprovisioned-\(UUID().uuidString)", domain: "unprovisioned-domain")

        let identity = await vault.identity(for: "unprovisioned-domain", makeNewIfNotFound: false)
        XCTAssertNil(identity)
    }

    func testNewSharedCellWithoutDomainIdentityFailsAndCreatesNothing() async throws {
        let vault = try XCTUnwrap(CellBase.defaultIdentityVault)
        let requester = try await provision("requester")
        let name = "Unprovisioned-\(UUID().uuidString)"
        try await register(name, domain: "unprovisioned-domain")

        do {
            _ = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: requester)
            XCTFail("A shared Cell must not get an owner nobody provisioned")
        } catch IdentityVaultError.noVaultIdentity {
            // Expected.
        }

        let identity = await vault.identity(for: "unprovisioned-domain", makeNewIfNotFound: false)
        XCTAssertNil(identity)
        let mapped = await resolver.cellUUID(for: name)
        XCTAssertNil(mapped)
    }

    /// Hosts such as Binding register resolves under a prompt-free startup
    /// vault and switch to the authenticated vault later.
    func testNewSharedCellIsOwnedByTheVaultThatIsCurrentWhenItIsCreated() async throws {
        _ = try await provision("private")
        let name = "CreatedAfterSwitch-\(UUID().uuidString)"
        try await resolver.addCellResolve(
            name: name, cellScope: .scaffoldUnique, identityDomain: "private", type: GeneralCell.self
        )
        let authenticatedVault = MockIdentityVault()
        _ = await authenticatedVault.identity(for: "someone-else", makeNewIfNotFound: true)
        CellBase.defaultIdentityVault = authenticatedVault
        let authenticated = try await provision("private")

        let resolved = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: authenticated)

        let owner = try await (resolved as? GeneralCell)?.getOwner(requester: authenticated)
        XCTAssertEqual(owner?.uuid, authenticated.uuid)
    }

    private func provision(_ domain: String) async throws -> Identity {
        let identity = await CellBase.defaultIdentityVault?.identity(for: domain, makeNewIfNotFound: true)
        return try XCTUnwrap(identity)
    }

    private func register(_ name: String, domain: String) async throws {
        resolver.tcUtility = TypedCellUtility(storage: UnavailableCellStorage())
        try await resolver.addCellResolve(
            name: name,
            cellScope: .scaffoldUnique,
            persistency: .persistant,
            identityDomain: domain,
            type: GeneralCell.self
        )
    }

    private func storeCell(owner: Identity) async throws -> (GeneralCell, URL) {
        let cell = await GeneralCell(owner: owner)
        cell.cellScope = .scaffoldUnique
        cell.persistancy = .persistant
        let directory = root.appendingPathComponent(cell.uuid)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = directory.appendingPathComponent("typedCell.json")
        try Data("stored".utf8).write(to: data)
        CellBase.typedCellUtility = SingleStoredCellUtility(cell: cell)
        return (cell, data)
    }
}

private final class SingleStoredCellUtility: TypedCellProtocol {
    private let cell: Emit?
    init(cell: Emit) { self.cell = cell }
    required init(storage: CellStorage) { cell = nil }
    func loadTypedEmitCell(with uuid: String) -> Emit? { cell?.uuid == uuid ? cell : nil }
    func loadTypedEmitCell(at path: String) -> Emit? { cell }
    func storeAsTypedCell(cellName: String, cell: Codable, uuid: String) {}
    func storeAsTypedCell(cellName: String, cell: Codable, uuid: String, options: CellStorageWriteOptions) {}
}

private struct UnavailableCellStorage: CellStorage {
    enum StorageError: Error { case unavailable }
    func loadEmitCell(with uuid: String, decoder: CellJSONCoder) throws -> Emit { throw StorageError.unavailable }
    func loadEmitCell(at path: String, decoder: CellJSONCoder) throws -> Emit { throw StorageError.unavailable }
    func storeCell(cellName: String, cell: Codable, uuid: String) throws {}
}
