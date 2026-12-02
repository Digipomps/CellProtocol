// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

// The node anchor: the little a node must remember outside cell storage so
// that cell storage cannot be swapped under it. Which cell holds the node
// ledger, the last ledger head the node signed, and the highest status list
// the node has accepted from each issuer.
//
// It only moves forward. The directory cell stays the one it was, a head is
// never replaced by an older one, and a status mark is never lowered. A
// store that cannot be read is "unavailable", which refuses; it is never
// read as "nothing stored".

/// What a node remembers outside cell storage.
public struct GroupNodeAnchor: Codable, Equatable, Sendable {
    public static let maximumCellUUIDLength = 128
    public static let maximumIssuers = 4096
    public static let maximumIssuerDIDBytes = 512
    public static let maximumSignatureBytes = 1024
    public static let payloadHashLength = 32

    /// The cell that holds the node ledger. nil until that cell exists.
    public var directoryCellUUID: String?
    /// The last ledger head the node signed and stored. nil until there is
    /// a ledger.
    public var head: GroupLedgerHead?
    /// The highest status list accepted per issuer DID.
    public var statusHighWaterMarks: [String: CredentialStatusHighWaterMark]

    public init(
        directoryCellUUID: String? = nil,
        head: GroupLedgerHead? = nil,
        statusHighWaterMarks: [String: CredentialStatusHighWaterMark] = [:]
    ) {
        self.directoryCellUUID = directoryCellUUID
        self.head = head
        self.statusHighWaterMarks = statusHighWaterMarks
    }

    /// Whether every field has a form a node could have written. A head must
    /// carry a signature that verifies under the key it names; whether that
    /// key is the node's is for the host to check against its identity vault.
    public var isWellFormed: Bool {
        if let directoryCellUUID {
            guard directoryCellUUID.isEmpty == false,
                  directoryCellUUID.unicodeScalars.count <= Self.maximumCellUUIDLength,
                  directoryCellUUID.unicodeScalars.allSatisfy({ $0.isASCII && $0.value > 0x20 && $0.value < 0x7F }) else {
                return false
            }
        }
        if let head {
            guard head.headHash.count == GroupLedgerRecord.hashLength,
                  head.signature.isEmpty == false,
                  head.signature.count <= Self.maximumSignatureBytes,
                  head.signatureIsValid() else {
                return false
            }
        }
        return Self.marksAreWellFormed(statusHighWaterMarks)
    }

    static func marksAreWellFormed(_ marks: [String: CredentialStatusHighWaterMark]) -> Bool {
        guard marks.count <= maximumIssuers else { return false }
        return marks.allSatisfy { issuerDID, mark in
            issuerDID.isEmpty == false
                && issuerDID.utf8.count <= maximumIssuerDIDBytes
                && mark.sequence >= 0
                && (mark.payloadHash.map { $0.count == payloadHashLength } ?? true)
        }
    }

    /// This anchor moved forward to what a host now offers, or a refusal.
    ///
    /// - The directory cell, once set, stays. Offering another, or none, is
    ///   refused.
    /// - The head is never replaced by an older one, by none, by one under
    ///   another node key, or by another head with the same sequence.
    /// - Status marks are only raised. A host that offers an older set
    ///   lowers nothing: per issuer the higher mark stays.
    public func advanced(to next: GroupNodeAnchor) throws -> GroupNodeAnchor {
        guard next.isWellFormed else { throw GroupNodeAnchorStoreError.malformed }
        var result = self
        if let held = directoryCellUUID {
            guard next.directoryCellUUID == held else {
                throw GroupNodeAnchorStoreError.directoryCellChanged
            }
        } else {
            result.directoryCellUUID = next.directoryCellUUID
        }
        result.head = try Self.advancedHead(from: head, to: next.head)
        for (issuerDID, offered) in next.statusHighWaterMarks {
            guard let held = result.statusHighWaterMarks[issuerDID] else {
                result.statusHighWaterMarks[issuerDID] = offered
                continue
            }
            if offered.sequence > held.sequence
                || (offered.sequence == held.sequence && held.payloadHash == nil) {
                result.statusHighWaterMarks[issuerDID] = offered
            }
        }
        guard result.isWellFormed else { throw GroupNodeAnchorStoreError.malformed }
        return result
    }

    private static func advancedHead(from held: GroupLedgerHead?, to next: GroupLedgerHead?) throws -> GroupLedgerHead? {
        guard let held else { return next }
        guard let next, next.sequence >= held.sequence else {
            throw GroupNodeAnchorStoreError.headRegression
        }
        guard GroupKeyMaterial.same(next.nodeKey, held.nodeKey) else {
            throw GroupNodeAnchorStoreError.nodeKeyChanged
        }
        if next.sequence == held.sequence {
            guard next.headHash == held.headHash else {
                throw GroupNodeAnchorStoreError.headConflict
            }
            return held
        }
        return next
    }

    /// This anchor with the status marks a registry is about to hold, or a
    /// refusal. Stricter than `advanced(to:)`: `marks` must be all marks, and
    /// none may be below, or missing from, what is stored. A registry that
    /// was not loaded from this anchor is thereby refused before it can
    /// serve a list the node has already seen replaced.
    public func raisingStatusHighWaterMarks(
        to marks: [String: CredentialStatusHighWaterMark]
    ) throws -> GroupNodeAnchor {
        guard Self.marksAreWellFormed(marks) else { throw GroupNodeAnchorStoreError.malformed }
        var result = self
        for (issuerDID, held) in statusHighWaterMarks {
            guard let offered = marks[issuerDID], offered.sequence >= held.sequence else {
                throw GroupNodeAnchorStoreError.statusMarkRegression
            }
            if offered.sequence == held.sequence, let heldHash = held.payloadHash {
                guard offered.payloadHash == heldHash else {
                    throw GroupNodeAnchorStoreError.statusMarkConflict
                }
            }
        }
        result.statusHighWaterMarks = marks
        return result
    }
}

/// What a host found where the node anchor is kept.
public enum GroupNodeAnchorLookup: Equatable, Sendable {
    /// The store answered, and holds no anchor: a node that has never run
    /// a group host.
    case none
    case found(GroupNodeAnchor)
    /// The store did not answer, or what it holds cannot be read. Every
    /// group then refuses `ledger_unavailable`.
    case unavailable
}

/// Why an anchor was not stored. No case carries anything from the store.
public enum GroupNodeAnchorStoreError: String, Error, Equatable, Sendable, CaseIterable {
    case unavailable = "node_anchor_unavailable"
    case malformed = "node_anchor_malformed"
    case directoryCellChanged = "directory_cell_changed"
    case headRegression = "head_regression"
    case headConflict = "head_conflict"
    case nodeKeyChanged = "node_key_changed"
    case statusMarkRegression = "status_mark_regression"
    case statusMarkConflict = "status_mark_conflict"
    case writeFailed = "node_anchor_write_failed"
    /// The write returned, and reading it back did not give what was written.
    case writeNotVerified = "node_anchor_write_not_verified"
}

/// Keeps the node anchor.
public protocol GroupNodeAnchorStoring: Sendable {
    func load() async -> GroupNodeAnchorLookup
    /// Stores `anchor` over what is held, moving forward only
    /// (`GroupNodeAnchor.advanced(to:)`). Returns only when what is held was
    /// read back.
    func store(_ anchor: GroupNodeAnchor) async throws
    /// Stores the status marks a registry is about to hold
    /// (`GroupNodeAnchor.raisingStatusHighWaterMarks(to:)`), leaving the rest
    /// of the anchor as it is. Synchronous, because the registry calls it
    /// inside `accept`, before the list is installed and served; throwing
    /// refuses the list.
    func storeStatusHighWaterMarks(_ marks: [String: CredentialStatusHighWaterMark]) throws
}

/// The node anchor as one small file in a directory outside cell storage.
/// Foundation only.
///
/// The directory must exist: a missing directory is a mount that is not
/// there, and reads as unavailable. Inside an existing directory a missing
/// file is "no anchor". Every write replaces the file whole, is synced, and
/// is read back before it is reported as stored.
///
/// One store object serialises its own reads and writes. Two processes on
/// one directory are not kept apart here; the ledger's own store is what
/// refuses a second writer.
public final class FileGroupNodeAnchorStore: GroupNodeAnchorStoring, @unchecked Sendable {
    public static let fileName = "group-node-anchor.json"
    public static let fileVersion = 1
    public static let maximumFileBytes = 1 << 20

    private struct File: Codable {
        var version: Int
        var directoryCellUUID: String?
        var head: GroupLedgerHead?
        var statusHighWaterMarks: [String: CredentialStatusHighWaterMark]
    }

    public let directory: URL
    private let lock = NSLock()

    public init(directory: URL) {
        self.directory = directory
    }

    public var fileURL: URL {
        directory.appendingPathComponent(Self.fileName, isDirectory: false)
    }

    public func load() async -> GroupNodeAnchorLookup {
        locked { read() }
    }

    public func store(_ anchor: GroupNodeAnchor) async throws {
        try locked {
            try replace { try ($0 ?? GroupNodeAnchor()).advanced(to: anchor) }
        }
    }

    public func storeStatusHighWaterMarks(_ marks: [String: CredentialStatusHighWaterMark]) throws {
        try locked {
            try replace { try ($0 ?? GroupNodeAnchor()).raisingStatusHighWaterMarks(to: marks) }
        }
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    // Caller holds the lock.
    private func replace(_ change: (GroupNodeAnchor?) throws -> GroupNodeAnchor) throws {
        let held: GroupNodeAnchor?
        switch read() {
        case .unavailable: throw GroupNodeAnchorStoreError.unavailable
        case .none: held = nil
        case .found(let anchor): held = anchor
        }
        let next = try change(held)
        if let held, held == next { return }
        try write(next)
        guard read() == .found(next) else {
            throw GroupNodeAnchorStoreError.writeNotVerified
        }
    }

    // Caller holds the lock.
    private func read() -> GroupNodeAnchorLookup {
        let manager = FileManager.default
        var isDirectory: ObjCBool = false
        guard manager.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return .unavailable
        }
        let path = fileURL.path
        // The directory's own listing decides whether there is a file, so
        // that a file which is there and cannot be opened is not "none".
        guard let names = try? manager.contentsOfDirectory(atPath: directory.path) else {
            return .unavailable
        }
        guard names.contains(Self.fileName) else { return .none }
        guard let attributes = try? manager.attributesOfItem(atPath: path),
              (attributes[.type] as? FileAttributeType) == .typeRegular,
              let size = (attributes[.size] as? NSNumber)?.intValue,
              size > 0, size <= Self.maximumFileBytes,
              let data = try? Data(contentsOf: fileURL),
              data.count == size,
              let file = try? JSONDecoder().decode(File.self, from: data),
              file.version == Self.fileVersion else {
            return .unavailable
        }
        let anchor = GroupNodeAnchor(
            directoryCellUUID: file.directoryCellUUID, head: file.head,
            statusHighWaterMarks: file.statusHighWaterMarks)
        return anchor.isWellFormed ? .found(anchor) : .unavailable
    }

    // Caller holds the lock.
    private func write(_ anchor: GroupNodeAnchor) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(File(
            version: Self.fileVersion, directoryCellUUID: anchor.directoryCellUUID, head: anchor.head,
            statusHighWaterMarks: anchor.statusHighWaterMarks)),
              data.count <= Self.maximumFileBytes else {
            throw GroupNodeAnchorStoreError.malformed
        }
        do {
            // Written beside the file and moved over it, so a crash leaves
            // the old file or the new one, never part of either.
            try data.write(to: fileURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            let handle = try FileHandle(forUpdating: fileURL)
            defer { try? handle.close() }
            try handle.synchronize()
        } catch {
            throw GroupNodeAnchorStoreError.writeFailed
        }
    }
}

/// Ties a node's status registry to its anchor store, so that the highest
/// status list seen from each issuer outlives a restart.
public enum GroupStatusHighWaterMarks {
    /// Makes `store` the place `registry` saves a raised mark before the
    /// list that raised it is installed, then loads the stored marks into
    /// the registry. A host calls it at construction, before any cell can
    /// offer a list.
    ///
    /// Throws `ledger_unavailable` when the store cannot be read. The saver
    /// stays set: the registry then installs no list that raises a mark
    /// until the store answers, and nothing is served on marks that could
    /// not be loaded.
    public static func bind(
        _ registry: CredentialStatusRegistry, to store: any GroupNodeAnchorStoring
    ) async throws {
        await registry.setHighWaterMarkSaver { marks in
            try store.storeStatusHighWaterMarks(marks)
        }
        switch await store.load() {
        case .unavailable:
            throw GroupEntityRefused(.ledgerUnavailable)
        case .none:
            return
        case .found(let anchor):
            await registry.restoreHighWaterMarkRecords(anchor.statusHighWaterMarks)
        }
    }
}
