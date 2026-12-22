// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@_spi(Testing) @testable import CellBase
import Foundation

#if canImport(CellVapor)
import CellVapor

/// The resolver keeps track of persistent owner-bound (identity- and
/// entity-unique) Cells in RAM and on disk, and decides alone when a new one
/// may be created. A stored Cell that cannot be found is an error, never a
/// reason to hand out a new, empty Cell (Vegar seq. 117, Kjetil 2026-12-17).
final class OwnerBoundCellRegisterTests: XCTestCase {
    private var previousVault: IdentityVaultProtocol?
    private var previousResolver: CellResolverProtocol?
    private var previousMasterKey: Data?
    private var previousDocumentRootPath: String?
    private var previousTypedCellUtility: TypedCellUtility?
    private var previousGlobalTypedCellUtility: TypedCellProtocol?
    private var tempRoot: URL!
    private let resolver = CellResolver.sharedInstance
    private let vault = MockIdentityVault()

    override func setUp() async throws {
        try await super.setUp()
        previousVault = CellBase.defaultIdentityVault
        previousResolver = CellBase.defaultCellResolver
        previousMasterKey = CellBase.persistedCellMasterKey
        previousDocumentRootPath = CellBase.documentRootPath
        previousTypedCellUtility = resolver.tcUtility
        previousGlobalTypedCellUtility = CellBase.typedCellUtility

        await resolver.resetRuntimeStateForTesting()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("owner-bound-register-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        CellBase.defaultIdentityVault = vault
        CellBase.defaultCellResolver = resolver
        CellBase.persistedCellMasterKey = Data(repeating: 0x52, count: 32)
        CellBase.documentRootPath = cellsRoot.path
        useStorage(FileSystemCellStorage())
    }

    override func tearDown() async throws {
        await resolver.resetRuntimeStateForTesting()
        CellBase.defaultIdentityVault = previousVault
        CellBase.defaultCellResolver = previousResolver
        CellBase.persistedCellMasterKey = previousMasterKey
        CellBase.documentRootPath = previousDocumentRootPath
        resolver.tcUtility = previousTypedCellUtility
        CellBase.typedCellUtility = previousGlobalTypedCellUtility
        try? FileManager.default.removeItem(at: tempRoot)
        try await super.tearDown()
    }

    private var cellsRoot: URL { tempRoot.appendingPathComponent("CellsContainer") }
    private var registerURL: URL { cellsRoot.appendingPathComponent(ResolverAuditor.durableRegisterFileName) }

    private func useStorage(_ storage: CellStorage) {
        let utility = TypedCellUtility(storage: storage)
        resolver.tcUtility = utility
        CellBase.typedCellUtility = utility
    }

    private func owner(_ context: String) async throws -> Identity {
        let identity = await vault.identity(for: context, makeNewIfNotFound: true)
        return try XCTUnwrap(identity)
    }

    private func register(_ name: String, domain: String) async throws {
        try await resolver.addCellResolve(
            name: name,
            cellScope: .identityUnique,
            persistency: .persistant,
            identityDomain: domain,
            type: GeneralCell.self
        )
    }

    /// Simulated process restart: RAM is gone, only disk remains. The host does
    /// NOT restore any identity mapping.
    private func restart(_ name: String, domain: String) async throws {
        await resolver.resetRuntimeStateForTesting()
        useStorage(FileSystemCellStorage())
        try await register(name, domain: domain)
    }

    func testStoredCellIsFoundAfterRestartWithoutHostRestore() async throws {
        let owner = try await owner("register-owner")
        let name = "OwnerBound-\(UUID().uuidString)"
        try await register(name, domain: "register-owner")
        let first = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: owner)
        XCTAssertTrue(FileManager.default.fileExists(atPath: registerURL.path), "the resolver writes its own register")

        try await restart(name, domain: "register-owner")
        let again = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: owner)
        XCTAssertEqual(again.uuid, first.uuid, "the stored Cell, not a new one")
    }

    func testMissingStoredCellIsAnErrorNotANewCell() async throws {
        let owner = try await owner("missing-owner")
        let name = "OwnerBound-\(UUID().uuidString)"
        try await register(name, domain: "missing-owner")
        let first = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: owner)

        try await restart(name, domain: "missing-owner")
        try FileManager.default.removeItem(at: cellsRoot.appendingPathComponent(first.uuid))
        do {
            _ = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: owner)
            XCTFail("a stored Cell that is gone must be reported, not replaced")
        } catch {
            // persistedCellUnavailable, or the storage's own unavailable error
        }
        let mappings = await resolver.identityNamedCells(requester: owner)
        XCTAssertEqual(mappings[owner.uuid]?[name], first.uuid, "the mapping is kept so the Cell can be recovered")
    }

    func testFailedWriteFailsCreationAndRecordsNothing() async throws {
        let owner = try await owner("write-failure-owner")
        let name = "OwnerBound-\(UUID().uuidString)"
        try await register(name, domain: "write-failure-owner")
        useStorage(FailingWriteCellStorage())
        do {
            _ = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: owner)
            XCTFail("a Cell that could not be written must not be handed out")
        } catch CellSetupError.persistedCellUnavailable {}
        let mappings = await resolver.identityNamedCells(requester: owner)
        XCTAssertNil(mappings[owner.uuid]?[name])
        XCTAssertFalse(FileManager.default.fileExists(atPath: registerURL.path))
    }

    func testUnreadableRegisterRefusesNewPersistentCells() async throws {
        let owner = try await owner("unreadable-owner")
        let name = "OwnerBound-\(UUID().uuidString)"
        try FileManager.default.createDirectory(at: cellsRoot, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: registerURL)
        try await restart(name, domain: "unreadable-owner")
        do {
            _ = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: owner)
            XCTFail("without a readable register the resolver cannot know there is no stored Cell")
        } catch CellSetupError.persistedCellUnavailable {}
        XCTAssertEqual(try Data(contentsOf: registerURL), Data("not json".utf8), "an unreadable register is never overwritten")
    }

    func testStaleHostTableDoesNotRemoveAStoredMapping() async throws {
        let owner = try await owner("stale-host-owner")
        let name = "OwnerBound-\(UUID().uuidString)"
        try await register(name, domain: "stale-host-owner")
        let first = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: owner)

        try await restart(name, domain: "stale-host-owner")
        await resolver.setIdentityNamedCells([owner.uuid: [:]], requester: owner)  // host restores an old, empty table
        try await restart(name, domain: "stale-host-owner")
        let again = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: owner)
        XCTAssertEqual(again.uuid, first.uuid)
    }
}

/// Reads like a filesystem without a stored Cell; every write fails.
private struct FailingWriteCellStorage: CellStorage {
    enum StorageError: Error { case writeFailed }

    func loadEmitCell(with uuid: String, decoder: CellJSONCoder) throws -> Emit {
        throw CocoaError(.fileReadNoSuchFile)
    }

    func loadEmitCell(at path: String, decoder: CellJSONCoder) throws -> Emit {
        throw CocoaError(.fileReadNoSuchFile)
    }

    func storeCell(cellName: String, cell: Codable, uuid: String) throws {
        throw StorageError.writeFailed
    }

    func storeCell(cellName: String, cell: Codable, uuid: String, options: CellStorageWriteOptions) throws {
        throw StorageError.writeFailed
    }
}
#endif
