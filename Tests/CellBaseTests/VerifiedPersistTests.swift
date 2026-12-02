// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@testable import CellBase

private final class VerifiedPersistProbeCell: GeneralCell, VerifiablePersistedState {
    enum CodingKeys: CodingKey {
        case value
    }

    var value: Int

    required init(owner: Identity) async {
        value = 0
        await super.init(owner: owner)
    }

    required init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        value = try container.decode(Int.self, forKey: .value)
        try super.init(from: decoder)
    }

    override func encode(to encoder: Encoder) throws {
        try super.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(value, forKey: .value)
    }

    func persistedStateDigest() throws -> Data {
        Data("\(uuid)|\(value)".utf8)
    }
}

/// Persistent and Codable, but with no digest to compare.
private final class UnverifiablePersistProbeCell: GeneralCell {}

/// Keeps the encoded snapshots in memory and misbehaves on request.
private final class ScriptedCellStorage: CellStorage, @unchecked Sendable {
    enum WriteBehaviour {
        case store
        case fail
        case dropSilently
    }

    struct WriteRefused: Error {}

    private let lock = NSLock()
    private var snapshots = [String: Data]()
    private var writeBehaviour = WriteBehaviour.store
    private var readTransform: ((Data) -> Data)?
    private var storeCalls = 0
    private var loadCalls = 0
    private var parkNextStore: TimeInterval?
    private let parked = DispatchSemaphore(value: 0)

    /// The next write encodes the Cell, then waits `seconds` before it
    /// replaces the snapshot: a writer caught between encode and rename.
    func parkNextStoreAfterEncode(for seconds: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        parkNextStore = seconds
    }

    /// Blocks until the parked write has encoded its snapshot.
    func waitUntilAWriteIsParked() -> Bool {
        parked.wait(timeout: .now() + 10) == .success
    }

    func setWriteBehaviour(_ behaviour: WriteBehaviour) {
        lock.lock(); defer { lock.unlock() }
        writeBehaviour = behaviour
    }

    func setReadTransform(_ transform: ((Data) -> Data)?) {
        lock.lock(); defer { lock.unlock() }
        readTransform = transform
    }

    var counts: (store: Int, load: Int) {
        lock.lock(); defer { lock.unlock() }
        return (storeCalls, loadCalls)
    }

    func snapshot(for uuid: String) -> Data? {
        lock.lock(); defer { lock.unlock() }
        return snapshots[uuid]
    }

    func loadEmitCell(with uuid: String, decoder: CellJSONCoder) throws -> Emit {
        let stored: Data? = {
            lock.lock(); defer { lock.unlock() }
            loadCalls += 1
            guard let data = snapshots[uuid] else { return nil }
            return readTransform?(data) ?? data
        }()
        guard let stored else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        guard let cell = try decoder.decodeEmitCell(from: stored) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return cell
    }

    func loadEmitCell(at path: String, decoder: CellJSONCoder) throws -> Emit {
        try loadEmitCell(with: path, decoder: decoder)
    }

    func storeCell(cellName: String, cell: Codable, uuid: String) throws {
        let behaviour: WriteBehaviour = {
            lock.lock(); defer { lock.unlock() }
            storeCalls += 1
            return writeBehaviour
        }()
        switch behaviour {
        case .fail:
            throw WriteRefused()
        case .dropSilently:
            return
        case .store:
            let data = try CellJSONCoder.encodeCell(cellClassName: cellName, cell: cell)
            let park: TimeInterval? = {
                lock.lock(); defer { lock.unlock() }
                defer { parkNextStore = nil }
                return parkNextStore
            }()
            if let park {
                parked.signal()
                Thread.sleep(forTimeInterval: park)
            }
            lock.lock(); defer { lock.unlock() }
            snapshots[uuid] = data
        }
    }
}

final class VerifiedPersistTests: XCTestCase {
    private var previousVault: IdentityVaultProtocol?
    private var previousResolver: CellResolverProtocol?
    private var previousTypedUtility: TypedCellProtocol?
    private var previousResolverTypedUtility: TypedCellUtility?

    override func setUp() {
        super.setUp()
        previousVault = CellBase.defaultIdentityVault
        previousResolver = CellBase.defaultCellResolver
        previousTypedUtility = CellBase.typedCellUtility
        previousResolverTypedUtility = CellResolver.sharedInstance.tcUtility

        CellBase.defaultIdentityVault = MockIdentityVault()
        CellBase.defaultCellResolver = CellResolver.sharedInstance
    }

    override func tearDown() {
        CellBase.defaultIdentityVault = previousVault
        CellBase.defaultCellResolver = previousResolver
        CellBase.typedCellUtility = previousTypedUtility
        CellResolver.sharedInstance.tcUtility = previousResolverTypedUtility
        super.tearDown()
    }

    // MARK: - Verified write

    func testVerifiedPersistReturnsDigestOfTheStoredSnapshot() async throws {
        let storage = try installStorage()
        let cell = try await makeProbeCell(value: 42)

        let digest = try await CellResolver.sharedInstance.persistCellSnapshotVerified(cell)

        XCTAssertEqual(digest, try cell.persistedStateDigest())
        XCTAssertEqual(storage.counts.store, 1)
        XCTAssertEqual(storage.counts.load, 1, "the snapshot must be reloaded through storage")
        let stored = try XCTUnwrap(
            CellResolver.sharedInstance.tcUtility?.loadTypedEmitCell(with: cell.uuid)
                as? VerifiedPersistProbeCell
        )
        XCTAssertEqual(stored.value, 42)
        XCTAssertFalse(stored === cell)
    }

    func testVerifiedPersistThrowsWhenStorageRefusesTheWrite() async throws {
        let storage = try installStorage()
        storage.setWriteBehaviour(.fail)
        let cell = try await makeProbeCell(value: 7)

        await assertVerifiedPersist(of: cell) { error in
            guard case .writeFailed = error else {
                return XCTFail("expected writeFailed, got \(error)")
            }
        }
        XCTAssertNil(storage.snapshot(for: cell.uuid))
        XCTAssertEqual(storage.counts.load, 0, "a refused write is not read back")
    }

    func testVerifiedPersistThrowsWhenStorageRefusesTheWriteOverAnOlderSnapshot() async throws {
        let storage = try installStorage()
        let cell = try await makeProbeCell(value: 1)
        try await CellResolver.sharedInstance.persistCellSnapshotVerified(cell)

        cell.value = 2
        storage.setWriteBehaviour(.fail)

        await assertVerifiedPersist(of: cell) { error in
            guard case .writeFailed = error else {
                return XCTFail("expected writeFailed, got \(error)")
            }
        }
    }

    func testVerifiedPersistThrowsWhenStorageSilentlyDropsTheFirstWrite() async throws {
        let storage = try installStorage()
        storage.setWriteBehaviour(.dropSilently)
        let cell = try await makeProbeCell(value: 7)

        await assertVerifiedPersist(of: cell) { error in
            XCTAssertEqual(error, .readBackMissing)
        }
        XCTAssertEqual(storage.counts.store, 1)
    }

    func testVerifiedPersistThrowsWhenStorageSilentlyDropsAnUpdate() async throws {
        let storage = try installStorage()
        let cell = try await makeProbeCell(value: 1)
        let firstDigest = try await CellResolver.sharedInstance.persistCellSnapshotVerified(cell)

        cell.value = 2
        storage.setWriteBehaviour(.dropSilently)
        let wantedDigest = try cell.persistedStateDigest()

        await assertVerifiedPersist(of: cell) { error in
            XCTAssertEqual(error, .digestMismatch(expected: wantedDigest, stored: firstDigest))
        }
    }

    func testVerifiedPersistThrowsWhenStorageReturnsAlteredBytes() async throws {
        let storage = try installStorage()
        let cell = try await makeProbeCell(value: 4242)
        storage.setReadTransform { data in
            let text = String(decoding: data, as: UTF8.self)
            return Data(text.replacingOccurrences(of: "4242", with: "4243").utf8)
        }

        await assertVerifiedPersist(of: cell) { error in
            guard case .digestMismatch(let expected, let stored) = error else {
                return XCTFail("expected digestMismatch, got \(error)")
            }
            XCTAssertEqual(expected, Data("\(cell.uuid)|4242".utf8))
            XCTAssertEqual(stored, Data("\(cell.uuid)|4243".utf8))
        }
        let written = try XCTUnwrap(storage.snapshot(for: cell.uuid))
        XCTAssertTrue(
            String(decoding: written, as: UTF8.self).contains("4242"),
            "the probe only alters bytes on the way out"
        )
    }

    func testVerifiedPersistThrowsWhenStoredBytesCanNotBeDecoded() async throws {
        let storage = try installStorage()
        let cell = try await makeProbeCell(value: 9)
        storage.setReadTransform { data in data.prefix(data.count / 2) }

        await assertVerifiedPersist(of: cell) { error in
            XCTAssertEqual(error, .readBackUnavailable)
        }
    }

    // MARK: - Overlapping writers

    func testOverlappingVerifiedPersistsLeaveTheLatestStateInStorage() async throws {
        let storage = try installStorage()
        let cell = try await makeProbeCell(value: 1)
        storage.parkNextStoreAfterEncode(for: 0.5)

        let first = Task { try await CellResolver.sharedInstance.persistCellSnapshotVerified(cell) }
        XCTAssertTrue(storage.waitUntilAWriteIsParked())

        // The first writer has encoded value 1 and not yet replaced the
        // snapshot. The second writer carries the newer state.
        cell.value = 2
        let secondDigest = try await CellResolver.sharedInstance.persistCellSnapshotVerified(cell)
        let firstDigest = try await first.value

        XCTAssertEqual(firstDigest, Data("\(cell.uuid)|1".utf8))
        XCTAssertEqual(secondDigest, Data("\(cell.uuid)|2".utf8))
        XCTAssertEqual(
            try storedValue(of: cell), 2,
            "a persist that was reported as verified must not be overwritten by an older encoding"
        )
    }

    func testVerifiedPersistIsNotOverwrittenByAnOverlappingUnverifiedPersist() async throws {
        let storage = try installStorage()
        let cell = try await makeProbeCell(value: 1)
        storage.parkNextStoreAfterEncode(for: 0.5)

        let stale = Task { await CellResolver.sharedInstance.persistCellSnapshot(cell) }
        XCTAssertTrue(storage.waitUntilAWriteIsParked())

        cell.value = 2
        try await CellResolver.sharedInstance.persistCellSnapshotVerified(cell)
        let staleReported = await stale.value

        XCTAssertTrue(staleReported)
        XCTAssertEqual(try storedValue(of: cell), 2)
    }

    func testPersistsOfDifferentCellsDoNotWaitForEachOther() async throws {
        let storage = try installStorage()
        let slow = try await makeProbeCell(value: 1)
        let other = try await makeProbeCell(value: 5)
        storage.parkNextStoreAfterEncode(for: 0.5)

        let slowPersist = Task { try await CellResolver.sharedInstance.persistCellSnapshotVerified(slow) }
        XCTAssertTrue(storage.waitUntilAWriteIsParked())

        try await CellResolver.sharedInstance.persistCellSnapshotVerified(other)
        XCTAssertNil(storage.snapshot(for: slow.uuid), "the other Cell must not wait for the parked write")
        XCTAssertEqual(try storedValue(of: other), 5)

        try await slowPersist.value
        XCTAssertEqual(try storedValue(of: slow), 1)
    }

    // MARK: - What storage holds after a failure

    func testErrorsTellWhetherTheStoredSnapshotMayHaveBeenReplaced() {
        let untouched: [CellPersistVerificationError] = [
            .cellNotPersistent, .cellNotVerifiable, .cellNotCodable, .runtimeNotReady("x"),
            .storageNotConfigured, .digestFailed("x"), .writeFailed("x")
        ]
        let unconfirmed: [CellPersistVerificationError] = [
            .readBackMissing, .readBackUnavailable, .readBackNotVerifiable,
            .readBackDigestFailed("x"), .digestMismatch(expected: Data([1]), stored: Data([2]))
        ]
        for error in untouched {
            XCTAssertFalse(error.storedSnapshotMayHaveBeenReplaced, "\(error)")
        }
        for error in unconfirmed {
            XCTAssertTrue(error.storedSnapshotMayHaveBeenReplaced, "\(error)")
        }
    }

    func testRefusedWriteLeavesThePreviousSnapshotAndSaysSo() async throws {
        let storage = try installStorage()
        let cell = try await makeProbeCell(value: 1)
        try await CellResolver.sharedInstance.persistCellSnapshotVerified(cell)

        cell.value = 2
        storage.setWriteBehaviour(.fail)

        await assertVerifiedPersist(of: cell) { error in
            XCTAssertFalse(error.storedSnapshotMayHaveBeenReplaced)
        }
        XCTAssertEqual(try storedValue(of: cell), 1)
    }

    func testUnconfirmedWriteStaysInStorageUntilTheKeptStateIsPersistedAgain() async throws {
        let storage = try installStorage()
        let cell = try await makeProbeCell(value: 1)
        try await CellResolver.sharedInstance.persistCellSnapshotVerified(cell)

        // The mutation is written, but the read-back fails.
        cell.value = 2
        storage.setReadTransform { data in data.prefix(data.count / 2) }
        await assertVerifiedPersist(of: cell) { error in
            XCTAssertEqual(error, .readBackUnavailable)
            XCTAssertTrue(error.storedSnapshotMayHaveBeenReplaced)
        }
        storage.setReadTransform(nil)
        XCTAssertEqual(
            try storedValue(of: cell), 2,
            "the unconfirmed write is not undone; the error says so"
        )

        // The caller refuses the mutation, rolls back and persists what it keeps.
        cell.value = 1
        try await CellResolver.sharedInstance.persistCellSnapshotVerified(cell)
        XCTAssertEqual(try storedValue(of: cell), 1)
    }

    func testAlteredReadBackIsReportedAsUnconfirmed() async throws {
        let storage = try installStorage()
        let cell = try await makeProbeCell(value: 4242)
        storage.setReadTransform { data in
            let text = String(decoding: data, as: UTF8.self)
            return Data(text.replacingOccurrences(of: "4242", with: "4243").utf8)
        }

        await assertVerifiedPersist(of: cell) { error in
            XCTAssertTrue(error.storedSnapshotMayHaveBeenReplaced)
        }
        XCTAssertNotNil(storage.snapshot(for: cell.uuid))
    }

    // MARK: - Preconditions

    func testVerifiedPersistThrowsWithoutStorage() async throws {
        _ = try installStorage()
        let cell = try await makeProbeCell(value: 3)
        CellResolver.sharedInstance.tcUtility = nil

        await assertVerifiedPersist(of: cell) { error in
            XCTAssertEqual(error, .storageNotConfigured)
        }
    }

    func testVerifiedPersistRefusesEphemeralCell() async throws {
        let storage = try installStorage()
        let cell = try await makeProbeCell(value: 3)
        cell.persistancy = .ephemeral

        await assertVerifiedPersist(of: cell) { error in
            XCTAssertEqual(error, .cellNotPersistent)
        }
        XCTAssertEqual(storage.counts.store, 0)
    }

    func testVerifiedPersistRefusesCellWithoutDigest() async throws {
        let storage = try installStorage()
        let owner = try await makeOwner()
        let cell = await UnverifiablePersistProbeCell(owner: owner)
        cell.persistancy = .persistant

        await assertVerifiedPersist(of: cell) { error in
            XCTAssertEqual(error, .cellNotVerifiable)
        }
        XCTAssertEqual(storage.counts.store, 0)
    }

    // MARK: - Large stack

    func testCellLargeStackCodingRunsOnTheLargeStackAndReturnsTheResult() throws {
        let observed = try CellLargeStackCoding.run { Thread.current.stackSize }
        XCTAssertEqual(observed, CellLargeStackCoding.stackSize)
        XCTAssertFalse(try CellLargeStackCoding.run { Thread.isMainThread })
    }

    func testCellLargeStackCodingRethrowsTheErrorOfTheWork() {
        struct Refused: Error, Equatable {}
        XCTAssertThrowsError(try CellLargeStackCoding.run { throw Refused() } as Int) { error in
            XCTAssertTrue(error is Refused)
        }
    }

    func testCellLargeStackCodingRoundTripsADeeplyNestedDocument() throws {
        indirect enum Nested: Codable, Equatable {
            case leaf(Int)
            case node(Nested)
        }
        var document = Nested.leaf(1)
        // Each level costs two JSON containers; Foundation's JSON coder
        // refuses documents deeper than 512 containers.
        for _ in 0..<200 {
            document = .node(document)
        }

        let data = try CellLargeStackCoding.encode(document)
        let decoded = try CellLargeStackCoding.decode(Nested.self, from: data)

        XCTAssertEqual(decoded, document)
    }

    // MARK: - Helpers

    private func installStorage() throws -> ScriptedCellStorage {
        let storage = ScriptedCellStorage()
        let utility = TypedCellUtility(storage: storage)
        try utility.register(
            name: String(describing: VerifiedPersistProbeCell.self),
            type: VerifiedPersistProbeCell.self
        )
        CellBase.typedCellUtility = utility
        CellResolver.sharedInstance.tcUtility = utility
        return storage
    }

    /// The value in the snapshot that storage holds, read without the probe's
    /// read transform getting a say in which bytes were written.
    private func storedValue(of cell: VerifiedPersistProbeCell) throws -> Int {
        let stored = try XCTUnwrap(
            CellResolver.sharedInstance.tcUtility?.loadTypedEmitCell(with: cell.uuid)
                as? VerifiedPersistProbeCell
        )
        return stored.value
    }

    private func makeOwner() async throws -> Identity {
        let identity = await CellBase.defaultIdentityVault?.identity(
            for: "private", makeNewIfNotFound: true
        )
        return try XCTUnwrap(identity)
    }

    private func makeProbeCell(value: Int) async throws -> VerifiedPersistProbeCell {
        let cell = await VerifiedPersistProbeCell(owner: try await makeOwner())
        cell.persistancy = .persistant
        cell.value = value
        return cell
    }

    private func assertVerifiedPersist(
        of cell: Emit,
        failsWith check: (CellPersistVerificationError) -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await CellResolver.sharedInstance.persistCellSnapshotVerified(cell)
            XCTFail("a write that was not verified must not be reported as stored", file: file, line: line)
        } catch let error as CellPersistVerificationError {
            check(error)
        } catch {
            XCTFail("unexpected error \(error)", file: file, line: line)
        }
    }
}
