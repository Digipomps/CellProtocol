// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@_spi(HAVENRuntime) @testable import CellBase
import CellBaseTestSupport

/// Proves that the tamper and failure switches of the test-support storage do
/// what suites built on it will rely on.
final class InMemoryCellStorageTests: XCTestCase {
    private var previousVault: IdentityVaultProtocol?
    private var previousPersistedCellMasterKey: Data?

    override func setUp() {
        super.setUp()
        previousVault = CellBase.defaultIdentityVault
        previousPersistedCellMasterKey = CellBase.persistedCellMasterKey
    }

    override func tearDown() {
        CellBase.defaultIdentityVault = previousVault
        CellBase.persistedCellMasterKey = previousPersistedCellMasterKey
        super.tearDown()
    }

    private static let typeName = "GeneralCell"

    private func makeUtility(_ storage: InMemoryCellStorage) throws -> TypedCellUtility {
        let utility = TypedCellUtility(storage: storage)
        try utility.register(name: Self.typeName, type: GeneralCell.self)
        return utility
    }

    private func makeCell() async -> GeneralCell {
        let vault = MockIdentityVault()
        CellBase.defaultIdentityVault = vault
        let owner = await vault.identity(for: "private", makeNewIfNotFound: true)!
        return await GeneralCell(owner: owner)
    }

    private enum Outcome: Equatable {
        case loaded(String)
        case missing
        case unavailable
    }

    private func outcome(_ utility: TypedCellUtility, uuid: String) -> Outcome {
        switch utility.loadTypedEmitCellResult(with: uuid) {
        case .loaded(let cell): return .loaded(cell.uuid)
        case .missing: return .missing
        case .unavailable: return .unavailable
        }
    }

    // MARK: - Baseline

    func testRoundTripByUUIDAndByPath() async throws {
        let storage = InMemoryCellStorage()
        let utility = try makeUtility(storage)
        let cell = await makeCell()

        try storage.storeCell(cellName: Self.typeName, cell: cell, uuid: cell.uuid)

        XCTAssertEqual(outcome(utility, uuid: cell.uuid), .loaded(cell.uuid))
        XCTAssertEqual(utility.loadTypedEmitCell(at: "CellsContainer/\(cell.uuid)")?.uuid, cell.uuid)
        XCTAssertEqual(storage.storedUUIDs, [cell.uuid])
        XCTAssertEqual(storage.writeAttempts, 1)
        XCTAssertEqual(storage.successfulWrites, 1)
        XCTAssertEqual(storage.loadAttempts, 2)
    }

    func testStoredBytesAreTheTypedCellEncoding() async throws {
        let storage = InMemoryCellStorage()
        let cell = await makeCell()
        try storage.storeCell(cellName: Self.typeName, cell: cell, uuid: cell.uuid)

        let bytes = try XCTUnwrap(storage.storedBytes(uuid: cell.uuid))
        XCTAssertFalse(CellPersistenceCrypto.isEncryptedEnvelope(bytes))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertFalse(object.isEmpty)
    }

    func testNeverStoredCellIsMissingNotUnavailable() throws {
        let storage = InMemoryCellStorage()
        let utility = try makeUtility(storage)

        XCTAssertEqual(outcome(utility, uuid: UUID().uuidString), .missing)
    }

    func testRemovedCellIsMissing() async throws {
        let storage = InMemoryCellStorage()
        let utility = try makeUtility(storage)
        let cell = await makeCell()
        try storage.storeCell(cellName: Self.typeName, cell: cell, uuid: cell.uuid)

        XCTAssertTrue(storage.remove(uuid: cell.uuid))
        XCTAssertFalse(storage.remove(uuid: cell.uuid))
        XCTAssertEqual(outcome(utility, uuid: cell.uuid), .missing)
    }

    // MARK: - Failure switches

    func testFailWritesThrowsAndKeepsPreviousBytes() async throws {
        let storage = InMemoryCellStorage()
        let utility = try makeUtility(storage)
        let cell = await makeCell()
        try storage.storeCell(cellName: Self.typeName, cell: cell, uuid: cell.uuid)
        let before = try XCTUnwrap(storage.storedBytes(uuid: cell.uuid))
        let other = await makeCell()

        storage.failWrites = true

        XCTAssertThrowsError(
            try storage.storeCell(cellName: Self.typeName, cell: other, uuid: cell.uuid)
        ) { error in
            XCTAssertEqual(error as? InMemoryCellStorage.Failure, .writeFailed)
        }
        XCTAssertThrowsError(
            try storage.storeCell(
                cellName: Self.typeName,
                cell: other,
                uuid: other.uuid,
                options: CellStorageWriteOptions()
            )
        )
        XCTAssertEqual(storage.storedBytes(uuid: cell.uuid), before)
        XCTAssertNil(storage.storedBytes(uuid: other.uuid))
        XCTAssertEqual(storage.writeAttempts, 3)
        XCTAssertEqual(storage.successfulWrites, 1)
        // Reads still work while writes fail.
        XCTAssertEqual(outcome(utility, uuid: cell.uuid), .loaded(cell.uuid))

        storage.failWrites = false
        try storage.storeCell(cellName: Self.typeName, cell: other, uuid: other.uuid)
        XCTAssertNotNil(storage.storedBytes(uuid: other.uuid))
    }

    /// `TypedCellUtility.storeAsTypedCell` swallows the storage error today;
    /// the switch must still leave nothing at rest so a read-back can tell.
    func testFailedWriteThroughTypedCellUtilityLeavesNothingAtRest() async throws {
        let storage = InMemoryCellStorage()
        let utility = try makeUtility(storage)
        let cell = await makeCell()
        storage.failWrites = true

        utility.storeAsTypedCell(cellName: Self.typeName, cell: cell, uuid: cell.uuid)

        XCTAssertEqual(storage.writeAttempts, 1)
        XCTAssertEqual(storage.successfulWrites, 0)
        XCTAssertEqual(outcome(utility, uuid: cell.uuid), .missing)
    }

    func testFailWritesAfterCountLetsExactlyThatManyThrough() async throws {
        let storage = InMemoryCellStorage()
        let first = await makeCell()
        let second = await makeCell()
        let third = await makeCell()

        storage.failWrites(afterSuccessfulWrites: 2)

        try storage.storeCell(cellName: Self.typeName, cell: first, uuid: first.uuid)
        try storage.storeCell(cellName: Self.typeName, cell: second, uuid: second.uuid)
        XCTAssertThrowsError(try storage.storeCell(cellName: Self.typeName, cell: third, uuid: third.uuid))
        XCTAssertThrowsError(try storage.storeCell(cellName: Self.typeName, cell: third, uuid: third.uuid))
        XCTAssertEqual(storage.storedUUIDs, [first.uuid, second.uuid].sorted())
        XCTAssertEqual(storage.successfulWrites, 2)
        XCTAssertEqual(storage.writeAttempts, 4)

        storage.failWrites = false
        try storage.storeCell(cellName: Self.typeName, cell: third, uuid: third.uuid)
        XCTAssertEqual(storage.successfulWrites, 3)

        storage.failWrites(afterSuccessfulWrites: 0)
        XCTAssertThrowsError(try storage.storeCell(cellName: Self.typeName, cell: first, uuid: first.uuid))
    }

    func testUnavailableIsReportedAsUnavailableForStoredAndAbsentCells() async throws {
        let storage = InMemoryCellStorage()
        let utility = try makeUtility(storage)
        let cell = await makeCell()
        try storage.storeCell(cellName: Self.typeName, cell: cell, uuid: cell.uuid)

        storage.isUnavailable = true

        XCTAssertEqual(outcome(utility, uuid: cell.uuid), .unavailable)
        XCTAssertEqual(outcome(utility, uuid: UUID().uuidString), .unavailable)
        XCTAssertNil(utility.loadTypedEmitCell(at: cell.uuid))
        XCTAssertThrowsError(
            try storage.loadEmitCell(with: cell.uuid, decoder: CellJSONCoder())
        ) { error in
            XCTAssertEqual(error as? InMemoryCellStorage.Failure, .unavailable)
        }
        // The bytes are untouched and come back when the backend does.
        XCTAssertNotNil(storage.storedBytes(uuid: cell.uuid))
        storage.isUnavailable = false
        XCTAssertEqual(outcome(utility, uuid: cell.uuid), .loaded(cell.uuid))
    }

    // MARK: - Tampering

    func testFlipByteChangesExactlyOneStoredByte() async throws {
        let storage = InMemoryCellStorage()
        let cell = await makeCell()
        try storage.storeCell(cellName: Self.typeName, cell: cell, uuid: cell.uuid)
        let before = try XCTUnwrap(storage.storedBytes(uuid: cell.uuid))

        try storage.flipByte(uuid: cell.uuid, at: 5, mask: 0x80)

        let after = try XCTUnwrap(storage.storedBytes(uuid: cell.uuid))
        XCTAssertEqual(after.count, before.count)
        let differing = zip(before, after).enumerated().filter { $0.element.0 != $0.element.1 }.map(\.offset)
        XCTAssertEqual(differing, [5])
        XCTAssertEqual(Array(after)[5], Array(before)[5] ^ 0x80)

        // A zero mask still changes the byte.
        try storage.flipByte(uuid: cell.uuid, at: 5, mask: 0)
        XCTAssertNotEqual(storage.storedBytes(uuid: cell.uuid), after)
    }

    func testStructuralByteFlipMakesStoredCellUnavailable() async throws {
        let storage = InMemoryCellStorage()
        let utility = try makeUtility(storage)
        let cell = await makeCell()
        try storage.storeCell(cellName: Self.typeName, cell: cell, uuid: cell.uuid)

        // Byte 0 is the opening brace of the typed-cell JSON.
        try storage.flipByte(uuid: cell.uuid, at: 0)

        XCTAssertEqual(outcome(utility, uuid: cell.uuid), .unavailable)
    }

    func testTruncatedBytesAreUnavailableNotMissing() async throws {
        let storage = InMemoryCellStorage()
        let utility = try makeUtility(storage)
        let cell = await makeCell()
        try storage.storeCell(cellName: Self.typeName, cell: cell, uuid: cell.uuid)
        let count = try XCTUnwrap(storage.storedBytes(uuid: cell.uuid)).count

        try storage.truncate(uuid: cell.uuid, toCount: count / 2)

        XCTAssertEqual(storage.storedBytes(uuid: cell.uuid)?.count, count / 2)
        XCTAssertEqual(outcome(utility, uuid: cell.uuid), .unavailable)

        try storage.truncate(uuid: cell.uuid, toCount: 0)
        XCTAssertEqual(storage.storedBytes(uuid: cell.uuid), Data())
        XCTAssertEqual(outcome(utility, uuid: cell.uuid), .unavailable)
    }

    /// The quiet kind of tampering: valid bytes of another cell under this
    /// cell's UUID. Storage alone cannot notice; the load succeeds with the
    /// wrong cell, which is what a digest check on top has to catch.
    func testSubstitutedBytesLoadAsTheOtherCell() async throws {
        let storage = InMemoryCellStorage()
        let utility = try makeUtility(storage)
        let cell = await makeCell()
        let other = await makeCell()
        XCTAssertNotEqual(cell.uuid, other.uuid)
        try storage.storeCell(cellName: Self.typeName, cell: cell, uuid: cell.uuid)
        try storage.storeCell(cellName: Self.typeName, cell: other, uuid: other.uuid)
        let otherBytes = try XCTUnwrap(storage.storedBytes(uuid: other.uuid))

        storage.replaceStoredBytes(uuid: cell.uuid, with: otherBytes)

        XCTAssertEqual(outcome(utility, uuid: cell.uuid), .loaded(other.uuid))
        // Tampering is not a write.
        XCTAssertEqual(storage.successfulWrites, 2)
    }

    func testTamperClosureEditsBytesInPlaceAndIgnoresWriteFailure() async throws {
        let storage = InMemoryCellStorage()
        let utility = try makeUtility(storage)
        let cell = await makeCell()
        try storage.storeCell(cellName: Self.typeName, cell: cell, uuid: cell.uuid)
        storage.failWrites = true

        try storage.tamper(uuid: cell.uuid) { bytes in
            bytes.append(contentsOf: Data("trailing garbage".utf8))
        }

        XCTAssertTrue(
            try XCTUnwrap(storage.storedBytes(uuid: cell.uuid)).suffix(16).elementsEqual(Data("trailing garbage".utf8))
        )
        XCTAssertEqual(outcome(utility, uuid: cell.uuid), .unavailable)
    }

    func testTamperingRefusesAbsentCellsAndBadOffsets() async throws {
        let storage = InMemoryCellStorage()
        let cell = await makeCell()

        XCTAssertThrowsError(try storage.flipByte(uuid: cell.uuid, at: 0)) { error in
            XCTAssertEqual(error as? InMemoryCellStorage.Failure, .nothingStored(uuid: cell.uuid))
        }

        try storage.storeCell(cellName: Self.typeName, cell: cell, uuid: cell.uuid)
        let before = try XCTUnwrap(storage.storedBytes(uuid: cell.uuid))

        XCTAssertThrowsError(try storage.flipByte(uuid: cell.uuid, at: before.count)) { error in
            XCTAssertEqual(
                error as? InMemoryCellStorage.Failure,
                .offsetOutOfRange(uuid: cell.uuid, offset: before.count, count: before.count)
            )
        }
        XCTAssertThrowsError(try storage.flipByte(uuid: cell.uuid, at: -1))
        XCTAssertThrowsError(try storage.truncate(uuid: cell.uuid, toCount: before.count + 1))
        XCTAssertEqual(storage.storedBytes(uuid: cell.uuid), before)
    }

    func testEncryptedBytesAreAuthenticatedSoAnyFlipIsUnavailable() async throws {
        CellBase.persistedCellMasterKey = Data(repeating: 0x2A, count: 32)
        let storage = InMemoryCellStorage()
        let utility = try makeUtility(storage)
        let cell = await makeCell()
        try storage.storeCell(
            cellName: Self.typeName,
            cell: cell,
            uuid: cell.uuid,
            options: CellStorageWriteOptions(
                ownerIdentityUUID: cell.owner.uuid,
                encryptedAtRestRequired: true
            )
        )
        let bytes = try XCTUnwrap(storage.storedBytes(uuid: cell.uuid))
        XCTAssertTrue(CellPersistenceCrypto.isEncryptedEnvelope(bytes))
        XCTAssertEqual(outcome(utility, uuid: cell.uuid), .loaded(cell.uuid))

        // Inside the base64 ciphertext, well past the envelope header.
        try storage.flipByte(uuid: cell.uuid, at: bytes.count - 12)

        XCTAssertEqual(outcome(utility, uuid: cell.uuid), .unavailable)
    }

    // MARK: - Restart

    func testSnapshotSeedsAnIndependentStorageWithCleanSwitches() async throws {
        let storage = InMemoryCellStorage()
        let cell = await makeCell()
        try storage.storeCell(cellName: Self.typeName, cell: cell, uuid: cell.uuid)
        storage.isUnavailable = true
        storage.failWrites = true

        let restarted = InMemoryCellStorage(contents: storage.snapshot())
        let utility = try makeUtility(restarted)

        XCTAssertFalse(restarted.isUnavailable)
        XCTAssertFalse(restarted.failWrites)
        XCTAssertEqual(restarted.writeAttempts, 0)
        XCTAssertEqual(outcome(utility, uuid: cell.uuid), .loaded(cell.uuid))

        // The two storages no longer share bytes.
        restarted.removeAll()
        XCTAssertNotNil(storage.storedBytes(uuid: cell.uuid))
        XCTAssertEqual(restarted.storedUUIDs, [])
    }

    func testConcurrentWritesAndTampersDoNotLoseCounts() async throws {
        let storage = InMemoryCellStorage()
        let cell = await makeCell()
        try storage.storeCell(cellName: Self.typeName, cell: cell, uuid: cell.uuid)
        let uuid = cell.uuid
        let typeName = Self.typeName

        await withTaskGroup(of: Void.self) { group in
            for index in 0..<40 {
                group.addTask {
                    if index.isMultiple(of: 2) {
                        storage.replaceStoredBytes(uuid: "extra-\(index)", with: Data([UInt8(index)]))
                    } else {
                        _ = try? storage.loadEmitCell(with: uuid, decoder: CellJSONCoder())
                    }
                    _ = typeName
                }
            }
        }

        XCTAssertEqual(storage.storedUUIDs.count, 21)
        XCTAssertEqual(storage.loadAttempts, 20)
    }
}
