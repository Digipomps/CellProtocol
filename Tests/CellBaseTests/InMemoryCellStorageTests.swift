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

    private func outcome(_ utility: TypedCellUtility, path: String) -> Outcome {
        switch utility.loadTypedEmitCellResult(at: path) {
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
        XCTAssertEqual(utility.loadTypedEmitCell(at: cell.uuid)?.uuid, cell.uuid)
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

    // MARK: - Same refusals as the file-backed storages

    /// A reference the path policy refuses must be `.unavailable` (refuse),
    /// never `.missing` (free to create).
    func testInvalidUUIDsAreUnavailableNotMissing() async throws {
        let storage = InMemoryCellStorage()
        let utility = try makeUtility(storage)
        let cell = await makeCell()
        try storage.storeCell(cellName: Self.typeName, cell: cell, uuid: cell.uuid)

        for uuid in ["", ".", "..", "a/b", "../\(cell.uuid)", "a\\b", String(repeating: "x", count: 256)] {
            XCTAssertEqual(outcome(utility, uuid: uuid), .unavailable, "uuid \(uuid.prefix(20))")
            XCTAssertThrowsError(try storage.loadEmitCell(with: uuid, decoder: CellJSONCoder())) { error in
                XCTAssertEqual(error as? CellStoragePathPolicy.Violation, .invalidComponent)
            }
        }
    }

    func testStoreWithInvalidUUIDThrowsAndStoresNothing() async throws {
        let storage = InMemoryCellStorage()
        let cell = await makeCell()

        for uuid in ["", "..", "../x", "a/b"] {
            XCTAssertThrowsError(
                try storage.storeCell(cellName: Self.typeName, cell: cell, uuid: uuid)
            ) { error in
                XCTAssertEqual(error as? CellStoragePathPolicy.Violation, .invalidComponent)
            }
        }
        XCTAssertEqual(storage.storedUUIDs, [])
        XCTAssertEqual(storage.writeAttempts, 4)
        XCTAssertEqual(storage.successfulWrites, 0)
    }

    /// The whole path is the location: a cell stored by UUID is not found
    /// under another directory, and malformed paths are refused.
    func testLoadByPathUsesTheWholePath() async throws {
        let storage = InMemoryCellStorage()
        let utility = try makeUtility(storage)
        let cell = await makeCell()
        try storage.storeCell(cellName: Self.typeName, cell: cell, uuid: cell.uuid)

        XCTAssertEqual(outcome(utility, path: cell.uuid), .loaded(cell.uuid))
        XCTAssertEqual(outcome(utility, path: "CellsContainer/\(cell.uuid)"), .missing)
        XCTAssertEqual(outcome(utility, path: "AnyOtherDir/\(cell.uuid)"), .missing)
        XCTAssertNil(utility.loadTypedEmitCell(at: "AnyOtherDir/\(cell.uuid)"))
        for path in ["", "x/../\(cell.uuid)", "\(cell.uuid)/", "/\(cell.uuid)", "./\(cell.uuid)", "a//\(cell.uuid)"] {
            XCTAssertEqual(outcome(utility, path: path), .unavailable, "path \(path)")
        }
        XCTAssertThrowsError(try storage.loadEmitCell(at: "", decoder: CellJSONCoder())) { error in
            XCTAssertEqual(error as? CellStoragePathPolicy.Violation, .invalidRelativePath)
        }
    }

    func testBytesPlacedUnderALongerPathLoadOnlyAtThatPath() async throws {
        let storage = InMemoryCellStorage()
        let utility = try makeUtility(storage)
        let cell = await makeCell()
        try storage.storeCell(cellName: Self.typeName, cell: cell, uuid: cell.uuid)
        let bytes = try XCTUnwrap(storage.storedBytes(uuid: cell.uuid))
        storage.remove(uuid: cell.uuid)

        storage.replaceStoredBytes(uuid: "CellsContainer/\(cell.uuid)", with: bytes)

        XCTAssertEqual(outcome(utility, path: "CellsContainer/\(cell.uuid)"), .loaded(cell.uuid))
        XCTAssertEqual(outcome(utility, uuid: cell.uuid), .missing)
        XCTAssertEqual(outcome(utility, path: cell.uuid), .missing)
    }

    func testStoredSizeLimitRefusesWritesAndLoads() async throws {
        let cell = await makeCell()
        let roomy = InMemoryCellStorage()
        try roomy.storeCell(cellName: Self.typeName, cell: cell, uuid: cell.uuid)
        let bytes = try XCTUnwrap(roomy.storedBytes(uuid: cell.uuid))
        XCTAssertEqual(roomy.maximumStoredCellBytes, PersistedCellFileIO.maximumStoredCellBytes)

        // One byte too small for this cell: the write is refused.
        let tight = InMemoryCellStorage(maximumStoredCellBytes: bytes.count - 1)
        XCTAssertThrowsError(
            try tight.storeCell(cellName: Self.typeName, cell: cell, uuid: cell.uuid)
        ) { error in
            XCTAssertEqual(error as? InMemoryCellStorage.Failure, .storedCellTooLarge)
        }
        XCTAssertNil(tight.storedBytes(uuid: cell.uuid))
        XCTAssertEqual(tight.successfulWrites, 0)

        // Bytes that grew past the limit at rest are unavailable, not missing.
        let exact = InMemoryCellStorage(maximumStoredCellBytes: bytes.count)
        let utility = try makeUtility(exact)
        try exact.storeCell(cellName: Self.typeName, cell: cell, uuid: cell.uuid)
        XCTAssertEqual(outcome(utility, uuid: cell.uuid), .loaded(cell.uuid))
        try exact.tamper(uuid: cell.uuid) { $0.append(0x20) }
        XCTAssertEqual(outcome(utility, uuid: cell.uuid), .unavailable)
        XCTAssertThrowsError(try exact.loadEmitCell(at: cell.uuid, decoder: CellJSONCoder())) { error in
            XCTAssertEqual(error as? InMemoryCellStorage.Failure, .storedCellTooLarge)
        }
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

    /// The natural way to write a substitution reads the storage from inside
    /// the tamper closure. That must not hang.
    func testTamperClosureMayReadTheSameStorage() async throws {
        let storage = InMemoryCellStorage()
        let utility = try makeUtility(storage)
        let cell = await makeCell()
        let other = await makeCell()
        try storage.storeCell(cellName: Self.typeName, cell: cell, uuid: cell.uuid)
        try storage.storeCell(cellName: Self.typeName, cell: other, uuid: other.uuid)
        let cellUUID = cell.uuid
        let otherUUID = other.uuid

        // On its own thread, so a deadlock fails this test instead of
        // hanging the whole run.
        let finished = expectation(description: "tamper returned")
        let thread = Thread {
            try? storage.tamper(uuid: cellUUID) { bytes in
                bytes = storage.storedBytes(uuid: otherUUID) ?? Data()
                _ = storage.storedUUIDs
                _ = storage.writeAttempts
            }
            finished.fulfill()
        }
        thread.start()
        let waited = await XCTWaiter().fulfillment(of: [finished], timeout: 10)
        guard waited == .completed else {
            // The storage is still locked; touching it again would hang here.
            return XCTFail("tamper did not return: its closure deadlocked reading the storage")
        }

        XCTAssertEqual(storage.storedBytes(uuid: cellUUID), storage.storedBytes(uuid: otherUUID))
        XCTAssertEqual(outcome(utility, uuid: cellUUID), .loaded(otherUUID))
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

    /// Flips one bit of the sealed bytes themselves, leaving the envelope
    /// well formed, so the refusal can only come from the authentication tag.
    /// The envelope is edited as JSON because its key order is not fixed: a
    /// flip at a fixed offset could land in a key name or in the owner field.
    func testEncryptedCiphertextBitFlipFailsAuthentication() async throws {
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

        let magicCount = 8 // "CELLENC1"
        func envelope(_ stored: Data) throws -> [String: Any] {
            try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(stored.dropFirst(magicCount))) as? [String: Any]
            )
        }
        func sealed(_ stored: Data) throws -> Data {
            try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(try envelope(stored)["combined"] as? String)))
        }
        let sealedBefore = try sealed(bytes)
        // ChaChaPoly combined = 12-byte nonce, ciphertext, 16-byte tag.
        XCTAssertGreaterThan(sealedBefore.count, 12 + 16)
        let flippedIndex = 12 + (sealedBefore.count - 12 - 16) / 2

        try storage.tamper(uuid: cell.uuid) { stored in
            var object = try envelope(stored)
            var combined = try sealed(stored)
            combined[combined.startIndex + flippedIndex] ^= 0x01
            object["combined"] = combined.base64EncodedString()
            stored = Data(stored.prefix(magicCount)) + (try JSONSerialization.data(withJSONObject: object))
        }

        // Still a well-formed envelope with the same owner and version, and
        // sealed bytes that differ from the original in exactly one bit.
        let after = try XCTUnwrap(storage.storedBytes(uuid: cell.uuid))
        XCTAssertTrue(CellPersistenceCrypto.isEncryptedEnvelope(after))
        let before = try envelope(bytes)
        let tampered = try envelope(after)
        XCTAssertEqual(tampered["version"] as? Int, before["version"] as? Int)
        XCTAssertEqual(tampered["ownerIdentityUUID"] as? String, before["ownerIdentityUUID"] as? String)
        let sealedAfter = try sealed(after)
        XCTAssertEqual(sealedAfter.count, sealedBefore.count)
        let differing = zip(sealedBefore, sealedAfter).enumerated().filter { $0.element.0 != $0.element.1 }
        XCTAssertEqual(differing.map(\.offset), [flippedIndex])

        XCTAssertEqual(outcome(utility, uuid: cell.uuid), .unavailable)
        XCTAssertThrowsError(try storage.loadEmitCell(with: cell.uuid, decoder: CellJSONCoder())) { error in
            guard case CellPersistenceCryptoError.decryptionFailed = error else {
                return XCTFail("expected decryptionFailed, got \(error)")
            }
        }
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
