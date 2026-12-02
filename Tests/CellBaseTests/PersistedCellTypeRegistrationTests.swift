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

    // A subclass whose metatype can travel in a superclass-typed variable.
    private class UpcastBase: Codable {}
    private final class UpcastDerived: UpcastBase {}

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

    // MARK: - A refused name has no decoder side effect

    func testRefusedDuplicateNameRegistersNoDecoder() async throws {
        let resolver = makeResolver()
        try await resolver.addCellResolve(
            name: "Vault",
            cellScope: .template,
            identityDomain: "private",
            type: SharedPersistedCell.self
        )

        do {
            try await addPersistentResolve("Vault", type: SecondNamespace.CollidingCell.self, to: resolver)
            XCTFail("A taken endpoint name must be refused")
        } catch ResolverAuditor.AuditorError.duplicatedEndpointName {
            // Expected.
        }

        // The refused type owns no coding name: the other type with the same
        // unqualified name can still be registered and stored.
        try await addPersistentResolve("Colliders", type: FirstNamespace.CollidingCell.self, to: resolver)
        let stored = await resolver.auditor.loadNamedResolve("Colliders")
        XCTAssertNotNil(stored)
    }

    func testRefusedDuplicateNameLeavesStrictRegisterFree() async throws {
        let resolver = makeResolver()
        try await addPersistentResolve("Shared", type: SharedPersistedCell.self, to: resolver)

        do {
            try await addPersistentResolve("Shared", type: FirstNamespace.CollidingCell.self, to: resolver)
            XCTFail("A taken endpoint name must be refused")
        } catch ResolverAuditor.AuditorError.duplicatedEndpointName {
            // Expected.
        }

        let utility = try XCTUnwrap(resolver.tcUtility)
        XCTAssertNoThrow(try utility.register(
            name: String(describing: FirstNamespace.CollidingCell.self),
            type: FirstNamespace.CollidingCell.self
        ))
    }

    func testDuplicateNameIsReportedBeforeAMissingUtility() async throws {
        let resolver = makeResolver(storage: nil)
        try await resolver.addCellResolve(
            name: "Existing",
            cellScope: .template,
            identityDomain: "private",
            type: SharedPersistedCell.self
        )

        do {
            try await addPersistentResolve("Existing", type: SharedPersistedCell.self, to: resolver)
            XCTFail("A taken endpoint name must be refused")
        } catch {
            // Callers match this error by its description to tolerate a repeat.
            XCTAssertEqual(String(describing: error), "duplicatedEndpointName")
        }
    }

    func testDuplicateNameIsReportedBeforeACodingNameCollision() async throws {
        let resolver = makeResolver()
        try await addPersistentResolve("Collider", type: FirstNamespace.CollidingCell.self, to: resolver)

        do {
            try await addPersistentResolve("Collider", type: SecondNamespace.CollidingCell.self, to: resolver)
            XCTFail("A taken endpoint name must be refused")
        } catch {
            XCTAssertEqual(String(describing: error), "duplicatedEndpointName")
        }
    }

    // MARK: - Recorded identity follows the decoder

    func testUpcastMetatypeIsRecordedAsTheTypeItDecodes() throws {
        let utility = TypedCellUtility(storage: InMemoryTypedCellStorage())
        let upcast: UpcastBase.Type = UpcastDerived.self
        let name = String(describing: UpcastDerived.self)

        // Installs a decoder for `UpcastBase`, whatever the variable holds.
        try utility.register(name: name, type: upcast)

        // The subclass is therefore not registered: accepting it silently
        // would decode its persisted cells as the superclass.
        XCTAssertThrowsError(try utility.registerIfNeeded(name: name, type: UpcastDerived.self)) { error in
            guard case TypedCellUtilityError.duplicatedCodingName = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        // The same static type again is a repeat, not a collision.
        XCTAssertNoThrow(try utility.registerIfNeeded(name: name, type: upcast))
        XCTAssertNoThrow(try utility.registerIfNeeded(name: name, type: UpcastBase.self))
    }

    // MARK: - Concurrent registration

    func testConcurrentFirstRegistrationsOfOneTypeNeverThrow() {
        let name = String(describing: SharedPersistedCell.self)
        let failures = FailureCounter()

        for _ in 0..<200 {
            let utility = TypedCellUtility(storage: InMemoryTypedCellStorage())
            DispatchQueue.concurrentPerform(iterations: 16) { index in
                do {
                    try utility.registerIfNeeded(name: name, type: SharedPersistedCell.self)
                    try utility.registerIfNeeded(name: "\(name)-\(index)", type: SharedPersistedCell.self)
                } catch {
                    failures.increment()
                }
                // A load reads the decoder table while others write it.
                _ = utility.loadTypedEmitCellResult(with: "absent-\(index)")
            }
        }

        XCTAssertEqual(failures.value, 0)
    }

    func testConcurrentPersistentResolvesOfOneTypeAreAllStored() async throws {
        let resolver = makeResolver()
        let names = (0..<24).map { "Concurrent\($0)" }

        try await withThrowingTaskGroup(of: Void.self) { group in
            for name in names {
                group.addTask {
                    try await resolver.addCellResolve(
                        name: name,
                        cellScope: .template,
                        persistency: .persistant,
                        identityDomain: "private",
                        type: SharedPersistedCell.self
                    )
                }
            }
            try await group.waitForAll()
        }

        let stored = await resolver.auditor.namedResolves().map(\.name).sorted()
        XCTAssertEqual(stored, names.sorted())
    }
}

private final class FailureCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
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
