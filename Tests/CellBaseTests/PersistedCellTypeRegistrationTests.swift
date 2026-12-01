// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@_spi(Testing) @testable import CellBase
import Foundation

/// One cell type may back several persistent resolves. Registering its decoder
/// must be idempotent, and must happen before the resolve is stored.
final class PersistedCellTypeRegistrationTests: XCTestCase {
    private final class SharedPersistedCell: GeneralCell {
        required init(owner: Identity) async {
            await super.init(owner: owner)
        }
        required init(from decoder: Decoder) throws { try super.init(from: decoder) }
    }

    // Two distinct types whose coding name, `String(describing:)`, is the same.
    private enum FirstNamespace {
        final class CollidingCell: GeneralCell {
            required init(owner: Identity) async {
                await super.init(owner: owner)
            }
            required init(from decoder: Decoder) throws { try super.init(from: decoder) }
        }
    }

    private enum SecondNamespace {
        final class CollidingCell: GeneralCell {
            required init(owner: Identity) async {
                await super.init(owner: owner)
            }
            required init(from decoder: Decoder) throws { try super.init(from: decoder) }
        }
    }

    private final class NotCodable {}

    private var previousVault: IdentityVaultProtocol?
    private var previousResolver: CellResolverProtocol?
    private var previousGlobalTypedCellUtility: TypedCellProtocol?

    override func setUp() {
        super.setUp()
        previousVault = CellBase.defaultIdentityVault
        previousResolver = CellBase.defaultCellResolver
        previousGlobalTypedCellUtility = CellBase.typedCellUtility
        CellBase.defaultIdentityVault = MockIdentityVault()
    }

    override func tearDown() {
        CellBase.defaultIdentityVault = previousVault
        CellBase.defaultCellResolver = previousResolver
        CellBase.typedCellUtility = previousGlobalTypedCellUtility
        super.tearDown()
    }

    private func makeResolver(storage: CellStorage? = InMemoryTypedCellStorage()) -> CellResolver {
        let resolver = CellResolver.makeIsolatedForTesting()
        if let storage {
            resolver.tcUtility = TypedCellUtility(storage: storage)
        }
        return resolver
    }

    private func addPersistentResolve<T: Emit & OwnerInstantiable>(
        _ name: String,
        type: T.Type,
        to resolver: CellResolver
    ) async throws {
        try await resolver.addCellResolve(
            name: name,
            cellScope: .template,
            persistency: .persistant,
            identityDomain: "private",
            type: type
        )
    }

    func testSecondPersistentNameForOneTypeDoesNotThrow() async throws {
        let resolver = makeResolver()

        try await addPersistentResolve("First", type: SharedPersistedCell.self, to: resolver)
        try await addPersistentResolve("Second", type: SharedPersistedCell.self, to: resolver)

        let names = await resolver.auditor.namedResolves().map(\.name).sorted()
        XCTAssertEqual(names, ["First", "Second"])
    }

    func testTypeRegisteredThroughTwoNamesStillDecodes() async throws {
        let storage = InMemoryTypedCellStorage()
        let resolver = makeResolver(storage: storage)
        try await addPersistentResolve("First", type: SharedPersistedCell.self, to: resolver)
        try await addPersistentResolve("Second", type: SharedPersistedCell.self, to: resolver)

        let resolvedOwner = await CellBase.defaultIdentityVault?.identity(for: "private", makeNewIfNotFound: true)
        let owner = try XCTUnwrap(resolvedOwner)
        let source = await SharedPersistedCell(owner: owner)
        let utility = try XCTUnwrap(resolver.tcUtility)
        utility.storeAsTypedCell(
            cellName: String(describing: SharedPersistedCell.self),
            cell: source,
            uuid: source.uuid
        )

        guard case .loaded(let loaded) = utility.loadTypedEmitCellResult(with: source.uuid) else {
            return XCTFail("The decoder registered through two resolve names must still load the cell")
        }
        XCTAssertTrue(loaded is SharedPersistedCell)
        XCTAssertEqual(loaded.uuid, source.uuid)
    }

    func testRegisterPersistedCellTypeIsIdempotent() throws {
        let resolver = makeResolver()

        try resolver.registerPersistedCellType(SharedPersistedCell.self)
        XCTAssertNoThrow(try resolver.registerPersistedCellType(SharedPersistedCell.self))
    }

    func testTypeRegisteredDirectlyCanThenBackAPersistentResolve() async throws {
        let resolver = makeResolver()
        try resolver.registerPersistedCellType(SharedPersistedCell.self)

        try await addPersistentResolve("AfterDirect", type: SharedPersistedCell.self, to: resolver)

        let stored = await resolver.auditor.loadNamedResolve("AfterDirect")
        XCTAssertNotNil(stored)
    }

    func testDifferentTypeUnderSameCodingNameStillThrows() async throws {
        let resolver = makeResolver()
        XCTAssertEqual(
            String(describing: FirstNamespace.CollidingCell.self),
            String(describing: SecondNamespace.CollidingCell.self)
        )
        try await addPersistentResolve("FirstCollider", type: FirstNamespace.CollidingCell.self, to: resolver)

        do {
            try await addPersistentResolve("SecondCollider", type: SecondNamespace.CollidingCell.self, to: resolver)
            XCTFail("Two types cannot share one coding name")
        } catch TypedCellUtilityError.duplicatedCodingName {
            // Expected.
        }

        // The failed registration must not leave a resolve behind.
        let stored = await resolver.auditor.loadNamedResolve("SecondCollider")
        XCTAssertNil(stored)
    }

    func testMissingUtilityFailsBeforeTheResolveIsStored() async throws {
        let resolver = makeResolver(storage: nil)

        do {
            try await addPersistentResolve("Late", type: SharedPersistedCell.self, to: resolver)
            XCTFail("A persistent resolve needs a persistence utility")
        } catch CellSetupError.missingPersistanceUtility {
            // Expected.
        }
        let storedWithoutUtility = await resolver.auditor.loadNamedResolve("Late")
        XCTAssertNil(storedWithoutUtility)

        // The name is still free once the host is configured correctly.
        resolver.tcUtility = TypedCellUtility(storage: InMemoryTypedCellStorage())
        try await addPersistentResolve("Late", type: SharedPersistedCell.self, to: resolver)
        let storedWithUtility = await resolver.auditor.loadNamedResolve("Late")
        XCTAssertNotNil(storedWithUtility)
    }

    func testRegisterPersistedCellTypeWithoutUtilityThrows() {
        let resolver = makeResolver(storage: nil)

        XCTAssertThrowsError(try resolver.registerPersistedCellType(SharedPersistedCell.self)) { error in
            guard case CellSetupError.missingPersistanceUtility = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func testTypeWithoutPersistedFormIsLeftAlone() {
        // No utility is needed for a type that cannot be persisted at all.
        let resolver = makeResolver(storage: nil)

        XCTAssertNoThrow(try resolver.registerPersistedCellType(NotCodable.self))
    }

    func testEphemeralResolveNeedsNoUtility() async throws {
        let resolver = makeResolver(storage: nil)

        try await resolver.addCellResolve(
            name: "Ephemeral",
            cellScope: .template,
            identityDomain: "private",
            type: SharedPersistedCell.self
        )

        let stored = await resolver.auditor.loadNamedResolve("Ephemeral")
        XCTAssertNotNil(stored)
    }

    func testStrictRegisterStillRejectsARepeatedName() throws {
        let utility = TypedCellUtility(storage: InMemoryTypedCellStorage())
        let name = String(describing: SharedPersistedCell.self)

        try utility.register(name: name, type: SharedPersistedCell.self)
        XCTAssertThrowsError(try utility.register(name: name, type: SharedPersistedCell.self)) { error in
            guard case TypedCellUtilityError.duplicatedCodingName = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        // The idempotent form accepts the type the strict form registered.
        XCTAssertNoThrow(try utility.registerIfNeeded(name: name, type: SharedPersistedCell.self))
    }
}

private final class InMemoryTypedCellStorage: CellStorage, @unchecked Sendable {
    enum StorageError: Error {
        case missing
        case notAnEmitCell
    }

    private let lock = NSLock()
    private var records = [String: Data]()

    func loadEmitCell(with uuid: String, decoder: CellJSONCoder) throws -> Emit {
        lock.lock()
        let data = records[uuid]
        lock.unlock()
        guard let data else { throw StorageError.missing }
        guard let cell = try decoder.decodeEmitCell(from: data) else {
            throw StorageError.notAnEmitCell
        }
        return cell
    }

    func loadEmitCell(at path: String, decoder: CellJSONCoder) throws -> Emit {
        try loadEmitCell(with: path, decoder: decoder)
    }

    func storeCell(cellName: String, cell: Codable, uuid: String) throws {
        let data = try CellJSONCoder.encodeCell(cellClassName: cellName, cell: cell)
        lock.lock()
        records[uuid] = data
        lock.unlock()
    }
}
