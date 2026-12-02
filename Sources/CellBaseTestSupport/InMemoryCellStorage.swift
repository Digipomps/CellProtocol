// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import CellBase

/// A `CellStorage` that keeps the stored bytes of every cell in memory, for
/// tests only.
///
/// It stores exactly the bytes a file-backed storage would write
/// (`CellJSONCoder.encodeCell` passed through `CellPersistenceCrypto`), so a
/// test can read, replace, flip or truncate them and then observe what a
/// reload makes of the result. Three switches model a misbehaving backend:
///
/// - `failWrites` / `failWrites(afterSuccessfulWrites:)`: `storeCell` throws
///   and leaves the previously stored bytes untouched.
/// - `isUnavailable`: every load throws an error that is *not* a "no such
///   file" error, so `TypedCellUtility` reports `.unavailable`, not `.missing`.
/// - the tamper functions: change the bytes at rest without going through
///   `storeCell`.
///
/// A cell that was never stored (or was removed) throws the same "no such
/// file" error as the file-backed storages, so it is reported as `.missing`.
///
/// Reference semantics: copies of the reference share one store. Use
/// `snapshot()` and `init(contents:)` to model a restart on the same bytes.
/// All members are safe to call from any thread.
public final class InMemoryCellStorage: CellStorage, @unchecked Sendable {

    public enum Failure: Error, Equatable {
        /// `storeCell` was refused by the write-failure switch.
        case writeFailed
        /// A load was refused by the `isUnavailable` switch.
        case unavailable
        /// The stored bytes decoded, but not to a cell that implements `Emit`.
        case invalidDataInStorage
        /// A tamper function was asked to change a cell that has no stored bytes.
        case nothingStored(uuid: String)
        /// A tamper function was given an offset outside the stored bytes.
        case offsetOutOfRange(uuid: String, offset: Int, count: Int)
    }

    private let lock = NSLock()
    private var bytesByUUID: [String: Data]
    private var _failWrites = false
    private var _successfulWritesBeforeFailure: Int?
    private var _isUnavailable = false
    private var _writeAttempts = 0
    private var _successfulWrites = 0
    private var _loadAttempts = 0

    /// Creates a storage, optionally on bytes taken from another storage's
    /// `snapshot()`. The switches start off and the counters at zero.
    public init(contents: [String: Data] = [:]) {
        self.bytesByUUID = contents
    }

    // MARK: - Failure switches

    /// When `true`, every `storeCell` throws `Failure.writeFailed` and the
    /// stored bytes stay as they were. Setting it clears any countdown set
    /// with `failWrites(afterSuccessfulWrites:)`.
    public var failWrites: Bool {
        get { withLock { _failWrites } }
        set {
            withLock {
                _failWrites = newValue
                _successfulWritesBeforeFailure = nil
            }
        }
    }

    /// Lets the next `count` writes succeed and fails every write after
    /// them, until `failWrites` is set to `false`. `count` 0 fails the next
    /// write. Used to walk a crash point through a sequence of persists.
    public func failWrites(afterSuccessfulWrites count: Int) {
        withLock {
            _failWrites = false
            _successfulWritesBeforeFailure = max(0, count)
        }
    }

    /// When `true`, every load throws `Failure.unavailable`, whether or not
    /// bytes are stored. Writes are not affected; combine with `failWrites`
    /// for a backend that is down in both directions.
    public var isUnavailable: Bool {
        get { withLock { _isUnavailable } }
        set { withLock { _isUnavailable = newValue } }
    }

    // MARK: - Counters

    /// Calls to `storeCell`, including refused ones and ones whose encoding threw.
    public var writeAttempts: Int { withLock { _writeAttempts } }
    /// Calls to `storeCell` that replaced the stored bytes.
    public var successfulWrites: Int { withLock { _successfulWrites } }
    /// Calls to either `loadEmitCell`, including refused and failed ones.
    public var loadAttempts: Int { withLock { _loadAttempts } }

    // MARK: - Bytes at rest

    /// The UUIDs that have stored bytes, sorted.
    public var storedUUIDs: [String] { withLock { bytesByUUID.keys.sorted() } }

    /// The bytes at rest for `uuid`, or `nil` when nothing is stored.
    public func storedBytes(uuid: String) -> Data? {
        withLock { bytesByUUID[uuid] }
    }

    /// A copy of everything at rest, for `init(contents:)`.
    public func snapshot() -> [String: Data] {
        withLock { bytesByUUID }
    }

    /// Removes the bytes for `uuid`. Returns whether anything was stored.
    @discardableResult
    public func remove(uuid: String) -> Bool {
        withLock { bytesByUUID.removeValue(forKey: uuid) != nil }
    }

    /// Removes all stored bytes. Switches and counters are left as they are.
    public func removeAll() {
        withLock { bytesByUUID.removeAll() }
    }

    // MARK: - Tampering

    /// Puts `bytes` at rest for `uuid` without encoding anything and without
    /// consulting the write-failure switch. Creates the entry if needed.
    public func replaceStoredBytes(uuid: String, with bytes: Data) {
        withLock { bytesByUUID[uuid] = bytes }
    }

    /// Hands the stored bytes of `uuid` to `mutate` and stores what it leaves.
    /// Throws `Failure.nothingStored` when the cell has no bytes.
    public func tamper(uuid: String, _ mutate: (inout Data) throws -> Void) throws {
        try withLock {
            guard var bytes = bytesByUUID[uuid] else {
                throw Failure.nothingStored(uuid: uuid)
            }
            try mutate(&bytes)
            bytesByUUID[uuid] = bytes
        }
    }

    /// XORs the byte at `offset` (counted from the first stored byte) with
    /// `mask`. A zero mask is replaced by `0x01` so the byte always changes.
    public func flipByte(uuid: String, at offset: Int, mask: UInt8 = 0x01) throws {
        try tamper(uuid: uuid) { bytes in
            guard offset >= 0, offset < bytes.count else {
                throw Failure.offsetOutOfRange(uuid: uuid, offset: offset, count: bytes.count)
            }
            let index = bytes.index(bytes.startIndex, offsetBy: offset)
            bytes[index] ^= (mask == 0 ? 0x01 : mask)
        }
    }

    /// Keeps only the first `count` stored bytes, as a torn write would.
    public func truncate(uuid: String, toCount count: Int) throws {
        try tamper(uuid: uuid) { bytes in
            guard count >= 0, count <= bytes.count else {
                throw Failure.offsetOutOfRange(uuid: uuid, offset: count, count: bytes.count)
            }
            bytes = Data(bytes.prefix(count))
        }
    }

    // MARK: - CellStorage

    public func loadEmitCell(with uuid: String, decoder: CellJSONCoder) throws -> Emit {
        let stored: Data = try withLock {
            _loadAttempts += 1
            if _isUnavailable {
                throw Failure.unavailable
            }
            guard let bytes = bytesByUUID[uuid] else {
                throw Self.noSuchStoredCell(uuid: uuid)
            }
            return bytes
        }
        let cellJSON = try CellPersistenceCrypto.decodeFromStorage(stored: stored, uuid: uuid)
        guard let cell = try decoder.decodeEmitCell(from: cellJSON) else {
            throw Failure.invalidDataInStorage
        }
        return cell
    }

    /// Loads by path. As in the file-backed storages, the last path component
    /// is the cell's UUID; the directories before it are ignored here.
    public func loadEmitCell(at path: String, decoder: CellJSONCoder) throws -> Emit {
        let uuid = path.split(separator: "/", omittingEmptySubsequences: true).last.map(String.init) ?? path
        return try loadEmitCell(with: uuid, decoder: decoder)
    }

    public func storeCell(cellName: String, cell: Codable, uuid: String) throws {
        try storeCell(cellName: cellName, cell: cell, uuid: uuid, options: CellStorageWriteOptions())
    }

    public func storeCell(
        cellName: String,
        cell: Codable,
        uuid: String,
        options: CellStorageWriteOptions
    ) throws {
        try withLock {
            _writeAttempts += 1
            if _failWrites {
                throw Failure.writeFailed
            }
            if let remaining = _successfulWritesBeforeFailure, remaining <= 0 {
                throw Failure.writeFailed
            }
        }
        let plaintext = try CellJSONCoder.encodeCell(cellClassName: cellName, cell: cell)
        let persisted = try CellPersistenceCrypto.encodeForStorage(
            plaintext: plaintext,
            uuid: uuid,
            options: options
        )
        try withLock {
            // Re-check: a switch may have been thrown while the cell was encoding.
            if _failWrites {
                throw Failure.writeFailed
            }
            if let remaining = _successfulWritesBeforeFailure {
                guard remaining > 0 else {
                    throw Failure.writeFailed
                }
                _successfulWritesBeforeFailure = remaining - 1
            }
            bytesByUUID[uuid] = persisted
            _successfulWrites += 1
        }
    }

    // MARK: - Private

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    /// The same error shape the file-backed storages throw for an absent
    /// file, which `TypedCellUtility` classifies as `.missing`.
    private static func noSuchStoredCell(uuid: String) -> NSError {
        NSError(
            domain: NSCocoaErrorDomain,
            code: CocoaError.Code.fileReadNoSuchFile.rawValue,
            userInfo: [NSLocalizedDescriptionKey: "No stored cell for \(uuid)"]
        )
    }
}
