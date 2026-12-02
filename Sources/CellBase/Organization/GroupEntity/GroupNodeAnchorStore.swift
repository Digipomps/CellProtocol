// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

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

    /// This anchor with the marks of the issuers in `raised` set to what a
    /// registry is about to hold for them, or a refusal. Stricter than
    /// `advanced(to:)`: a mark below the stored one, or another list at the
    /// stored sequence, refuses all of `raised`. A registry that was not
    /// loaded from this anchor is thereby refused before it can serve a list
    /// the node has already seen replaced.
    ///
    /// An issuer that is not in `raised` keeps its mark, so what is wrong
    /// with one issuer's mark never refuses another issuer's. When the
    /// anchor holds `maximumIssuers` marks a new issuer is refused
    /// (`status_marks_full`); issuers already held are still raised. A mark
    /// is never dropped to make room: dropping one would let that issuer's
    /// older list back in.
    public func raisingStatusHighWaterMarks(
        to raised: [String: CredentialStatusHighWaterMark]
    ) throws -> GroupNodeAnchor {
        guard Self.marksAreWellFormed(raised) else { throw GroupNodeAnchorStoreError.malformed }
        var result = self
        for (issuerDID, offered) in raised {
            if let held = statusHighWaterMarks[issuerDID] {
                guard offered.sequence >= held.sequence else {
                    throw GroupNodeAnchorStoreError.statusMarkRegression
                }
                if offered.sequence == held.sequence, let heldHash = held.payloadHash {
                    guard offered.payloadHash == heldHash else {
                        throw GroupNodeAnchorStoreError.statusMarkConflict
                    }
                }
            }
            result.statusHighWaterMarks[issuerDID] = offered
        }
        guard result.statusHighWaterMarks.count <= Self.maximumIssuers else {
            throw GroupNodeAnchorStoreError.statusMarksFull
        }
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
    /// The anchor holds as many issuers' marks as it can; a new issuer's
    /// mark is not stored. Issuers already held are not affected.
    case statusMarksFull = "status_marks_full"
    /// The registry already saves its marks to another anchor store. A
    /// process keeps one node anchor.
    case registryBoundToAnotherStore = "status_registry_bound_to_another_store"
}

/// Keeps the node anchor.
public protocol GroupNodeAnchorStoring: Sendable {
    /// Names the place the anchor is kept. Two store objects with the same
    /// identity keep one and the same anchor; two with different identities
    /// keep two. Never empty.
    var anchorIdentity: String { get }
    func load() async -> GroupNodeAnchorLookup
    /// Stores `anchor` over what is held, moving forward only
    /// (`GroupNodeAnchor.advanced(to:)`). Returns only when what was written
    /// has been handed to the storage to keep, and reads back as written.
    func store(_ anchor: GroupNodeAnchor) async throws
    /// Raises the status marks of the issuers in `raised` to what a registry
    /// is about to hold for them
    /// (`GroupNodeAnchor.raisingStatusHighWaterMarks(to:)`), leaving every
    /// other mark and the rest of the anchor as they are. Synchronous,
    /// because the registry calls it inside `accept`, before the list is
    /// installed and served; throwing refuses the list.
    func storeStatusHighWaterMarks(_ raised: [String: CredentialStatusHighWaterMark]) throws
}

/// The node anchor as one small file in a directory outside cell storage.
///
/// The directory must exist: a missing directory is a mount that is not
/// there, and reads as unavailable. Inside an existing directory a missing
/// file is "no anchor".
///
/// Every change reads the file, writes the whole new file beside it, syncs
/// it, moves it over the old one and syncs the directory, so that the move
/// itself is on the storage before the change is reported as stored. A
/// crash leaves the old file or the new one. If a step after the move
/// fails the change is reported as not stored although the file may hold
/// it; since the anchor only moves forward, offering the same change again
/// then succeeds.
///
/// A change holds an exclusive lock on the directory from the read to the
/// last sync. Every store object on the directory takes it, in this process
/// and in others, so no change is built on a file another writer has since
/// replaced. A directory that cannot be locked is unavailable.
public final class FileGroupNodeAnchorStore: GroupNodeAnchorStoring, @unchecked Sendable {
    public static let fileName = "group-node-anchor.json"
    public static let fileVersion = 1
    public static let maximumFileBytes = 1 << 20
    static let temporaryFileName = ".group-node-anchor.json.tmp"

    private struct File: Codable {
        var version: Int
        var directoryCellUUID: String?
        var head: GroupLedgerHead?
        var statusHighWaterMarks: [String: CredentialStatusHighWaterMark]
    }

    /// The steps of a write that reach the storage. Tests replace them to
    /// make one fail, and to see their order.
    struct Operations: Sendable {
        /// Makes the written file's bytes durable. False when it could not.
        var syncFile: @Sendable (Int32) -> Bool = { FileGroupNodeAnchorStore.syncDescriptor($0) }
        /// Moves the written file over the anchor file. False when it could not.
        var moveIntoPlace: @Sendable (_ from: String, _ to: String) -> Bool = { rename($0, $1) == 0 }
        /// Makes the move durable. False when it could not.
        var syncDirectory: @Sendable (Int32) -> Bool = { FileGroupNodeAnchorStore.syncDescriptor($0) }
        /// Runs after the last sync, before the file is read back.
        var beforeReadBack: @Sendable () -> Void = {}

        init() {}
    }

    /// One lock per directory for all store objects in the process. The
    /// directory lock alone does not keep two of them apart on a file
    /// system where it is a per-process lock.
    private final class PathLocks: @unchecked Sendable {
        static let shared = PathLocks()
        private let lock = NSLock()
        private var locks: [String: NSLock] = [:]

        func lock(for path: String) -> NSLock {
            lock.lock()
            defer { lock.unlock() }
            if let held = locks[path] { return held }
            let made = NSLock()
            locks[path] = made
            return made
        }
    }

    public let directory: URL
    private let operations: Operations

    public convenience init(directory: URL) {
        self.init(directory: directory, operations: Operations())
    }

    init(directory: URL, operations: Operations) {
        self.directory = directory
        self.operations = operations
    }

    public var fileURL: URL {
        directory.appendingPathComponent(Self.fileName, isDirectory: false)
    }

    /// The directory with links followed, so that two paths to one directory
    /// are one anchor.
    public var anchorIdentity: String {
        "file:" + directory.resolvingSymlinksInPath().standardizedFileURL.path
    }

    public func load() async -> GroupNodeAnchorLookup {
        loadNow()
    }

    public func store(_ anchor: GroupNodeAnchor) async throws {
        try storeNow(anchor)
    }

    func loadNow() -> GroupNodeAnchorLookup {
        // The file is only ever replaced whole, so a read needs no lock.
        read()
    }

    func storeNow(_ anchor: GroupNodeAnchor) throws {
        try replace { try ($0 ?? GroupNodeAnchor()).advanced(to: anchor) }
    }

    public func storeStatusHighWaterMarks(_ raised: [String: CredentialStatusHighWaterMark]) throws {
        try replace { try ($0 ?? GroupNodeAnchor()).raisingStatusHighWaterMarks(to: raised) }
    }

    private func replace(_ change: (GroupNodeAnchor?) throws -> GroupNodeAnchor) throws {
        let processLock = PathLocks.shared.lock(for: anchorIdentity)
        processLock.lock()
        defer { processLock.unlock() }

        let directoryDescriptor = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directoryDescriptor >= 0 else { throw GroupNodeAnchorStoreError.unavailable }
        defer { close(directoryDescriptor) }
        guard Self.lockExclusively(directoryDescriptor) else { throw GroupNodeAnchorStoreError.unavailable }
        defer { flock(directoryDescriptor, LOCK_UN) }

        let held: GroupNodeAnchor?
        switch read() {
        case .unavailable: throw GroupNodeAnchorStoreError.unavailable
        case .none: held = nil
        case .found(let anchor): held = anchor
        }
        let next = try change(held)
        if let held, held == next { return }
        try writeFile(next, directoryDescriptor: directoryDescriptor)
        // Catches a file that is not what was written. It reads through the
        // system's cache and says nothing about the storage; the syncs do.
        operations.beforeReadBack()
        guard read() == .found(next) else {
            throw GroupNodeAnchorStoreError.writeNotVerified
        }
    }

    private static func lockExclusively(_ descriptor: Int32) -> Bool {
        while true {
            if flock(descriptor, LOCK_EX) == 0 { return true }
            if errno != EINTR { return false }
        }
    }

    static func syncDescriptor(_ descriptor: Int32) -> Bool {
        #if canImport(Darwin)
        // fsync on Darwin leaves the bytes in the drive's cache.
        if fcntl(descriptor, F_FULLFSYNC) == 0 { return true }
        #endif
        while true {
            if fsync(descriptor) == 0 { return true }
            if errno != EINTR { return false }
        }
    }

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

    // Caller holds the directory lock.
    private func writeFile(_ anchor: GroupNodeAnchor, directoryDescriptor: Int32) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(File(
            version: Self.fileVersion, directoryCellUUID: anchor.directoryCellUUID, head: anchor.head,
            statusHighWaterMarks: anchor.statusHighWaterMarks)),
              data.count <= Self.maximumFileBytes else {
            throw GroupNodeAnchorStoreError.malformed
        }
        let temporaryPath = directory.appendingPathComponent(Self.temporaryFileName, isDirectory: false).path
        // What an interrupted write left behind. Nobody else writes here:
        // the directory lock is held.
        unlink(temporaryPath)
        let descriptor = open(
            temporaryPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard descriptor >= 0 else { throw GroupNodeAnchorStoreError.writeFailed }
        let written = Self.writeAll(data, to: descriptor) && operations.syncFile(descriptor)
        guard close(descriptor) == 0, written else {
            unlink(temporaryPath)
            throw GroupNodeAnchorStoreError.writeFailed
        }
        guard operations.moveIntoPlace(temporaryPath, fileURL.path) else {
            unlink(temporaryPath)
            throw GroupNodeAnchorStoreError.writeFailed
        }
        // Without this the move itself can be lost with the power, and the
        // old file would be back after it was reported replaced.
        guard operations.syncDirectory(directoryDescriptor) else {
            throw GroupNodeAnchorStoreError.writeFailed
        }
    }

    private static func writeAll(_ data: Data, to descriptor: Int32) -> Bool {
        data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) -> Bool in
            var offset = 0
            while offset < buffer.count {
                let count = write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                if count < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if count == 0 { return false }
                offset += count
            }
            return true
        }
    }
}

/// Ties a node's status registry to its anchor store, so that the highest
/// status list seen from each issuer outlives a restart.
public enum GroupStatusHighWaterMarks {
    /// Which stores each registry in the process saves to.
    ///
    /// A binding made with `bind(_:to:)` is for the life of the registry,
    /// and is the registry's only one. A binding a host makes lasts while
    /// the host's holder object lives, and several hosts with stores of
    /// their own bind one registry together: a raised mark is then saved to
    /// every one of their stores before the list that raised it is
    /// installed.
    private final class Bindings: @unchecked Sendable {
        static let shared = Bindings()

        private final class WeakHolder {
            weak var object: AnyObject?
            init(_ object: AnyObject) { self.object = object }
        }

        private struct Binding {
            var anchorIdentity: String
            /// Bound by `bind(_:to:)`: for the life of the registry.
            var permanent: Bool
            var holders: [WeakHolder]
            var saver: Saver

            var isLive: Bool {
                permanent || holders.contains { $0.object != nil }
            }
        }

        private struct Entry {
            weak var registry: CredentialStatusRegistry?
            var bindings: [Binding]
        }

        private let lock = NSLock()
        private var entries: [ObjectIdentifier: Entry] = [:]

        // Caller holds the lock.
        private func prune() {
            entries = entries.filter { $0.value.registry != nil }
            for key in entries.keys {
                entries[key]?.bindings.removeAll { $0.isLive == false }
            }
        }

        /// True when `registry` now saves to `anchorIdentity` through
        /// `saver`. Refused when a binding for the life of the registry is
        /// to another anchor, or when one for the life of the registry is
        /// asked for while another anchor is bound.
        func claim(
            _ registry: CredentialStatusRegistry, for anchorIdentity: String,
            heldBy holder: AnyObject?, saver: Saver
        ) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            prune()
            let key = ObjectIdentifier(registry)
            var entry = entries[key] ?? Entry(registry: registry, bindings: [])
            if let index = entry.bindings.firstIndex(where: { $0.anchorIdentity == anchorIdentity }) {
                // Bound again to the same anchor: loaded again.
                entry.bindings[index].saver = saver
                if let holder {
                    entry.bindings[index].holders.append(WeakHolder(holder))
                } else {
                    entry.bindings[index].permanent = true
                }
                entries[key] = entry
                return true
            }
            let others = entry.bindings
            if others.contains(where: \.permanent) || (holder == nil && others.isEmpty == false) {
                return false
            }
            entry.bindings.append(Binding(
                anchorIdentity: anchorIdentity, permanent: holder == nil,
                holders: holder.map { [WeakHolder($0)] } ?? [], saver: saver))
            entries[key] = entry
            return true
        }

        /// Takes back a host's binding whose store could not be loaded, so a
        /// store one host cannot read does not stop every other host's lists.
        func release(_ registry: CredentialStatusRegistry, anchorIdentity: String, saver: Saver) {
            lock.lock()
            defer { lock.unlock() }
            let key = ObjectIdentifier(registry)
            entries[key]?.bindings.removeAll {
                $0.anchorIdentity == anchorIdentity && $0.permanent == false && $0.saver === saver
            }
        }

        /// The savers of the live bindings of the registry filed under `key`.
        func savers(for key: ObjectIdentifier) -> [Saver] {
            lock.lock()
            defer { lock.unlock() }
            guard let entry = entries[key], entry.registry != nil else { return [] }
            return entry.bindings.filter(\.isLive).map(\.saver)
        }

        func reset() {
            lock.lock()
            defer { lock.unlock() }
            entries = [:]
        }
    }

    /// Forgets which stores each registry saves to, and takes `registry`'s
    /// saver away. Tests only: a test that binds the process's registry to a
    /// store of its own lets the next test bind it to another.
    package static func resetBindingsForTesting(_ registry: CredentialStatusRegistry) async {
        Bindings.shared.reset()
        await registry.setHighWaterMarkSaver(nil)
    }

    /// What a bound registry calls from `accept`. It hands the store only
    /// the marks that changed since the registry last saved, so a mark the
    /// store refuses for one issuer never refuses another issuer's list.
    private final class Saver: @unchecked Sendable {
        private let store: any GroupNodeAnchorStoring
        private let lock = NSLock()
        /// The registry's marks as the store last took them. nil until the
        /// stored marks are loaded into the registry: nothing is saved, and
        /// so no list is installed, on top of marks that were not read.
        private var saved: [String: CredentialStatusHighWaterMark]?

        init(store: any GroupNodeAnchorStoring) {
            self.store = store
        }

        func loaded(_ marks: [String: CredentialStatusHighWaterMark]) {
            lock.lock()
            defer { lock.unlock() }
            saved = marks
        }

        func save(_ marks: [String: CredentialStatusHighWaterMark]) throws {
            lock.lock()
            defer { lock.unlock() }
            guard let saved else { throw GroupNodeAnchorStoreError.unavailable }
            let raised = marks.filter { saved[$0.key] != $0.value }
            if raised.isEmpty == false {
                try store.storeStatusHighWaterMarks(raised)
            }
            self.saved = marks
        }
    }

    /// Makes `store` the place `registry` saves a raised mark before the
    /// list that raised it is installed, then loads the stored marks into
    /// the registry. A host calls it at start, before any cell can offer a
    /// list.
    ///
    /// A registry bound this way saves to one anchor, for its life. Binding
    /// it again to the same anchor (`anchorIdentity`) loads again; binding
    /// it to another is refused with `status_registry_bound_to_another_store`
    /// and changes nothing: the first store stays the one the registry
    /// saves to.
    ///
    /// Throws `ledger_unavailable` when the store cannot be read, or cannot
    /// take a mark the registry already held above the stored one. The
    /// registry stays bound: it then installs no list that raises a mark
    /// until a later bind to the same anchor succeeds, and nothing is served
    /// on marks that could not be loaded.
    ///
    /// A list the registry accepted before the bind at the same sequence as
    /// the stored mark, and with another hash, stays as it is in the
    /// registry until the process ends; only that issuer is affected.
    ///
    /// Code that sets the registry's saver directly, with
    /// `setHighWaterMarkSaver`, unbinds it without this type knowing.
    public static func bind(
        _ registry: CredentialStatusRegistry, to store: any GroupNodeAnchorStoring
    ) async throws {
        try await bind(registry, to: store, holder: nil)
    }

    /// The binding a host makes: it lasts while `holder` lives. Hosts with
    /// stores of their own bind one registry together, as all hosts in a
    /// process bind `CredentialStatusRegistry.shared`; a raised mark is then
    /// saved to each of their stores before the list is installed. A host
    /// whose store cannot be loaded is not bound, and throws; its groups are
    /// refused, and the other hosts' lists are not held up by it. Refused
    /// only while the registry is bound for its life to another anchor.
    static func bind(
        _ registry: CredentialStatusRegistry, to store: any GroupNodeAnchorStoring, heldBy holder: AnyObject
    ) async throws {
        try await bind(registry, to: store, holder: holder)
    }

    private static func bind(
        _ registry: CredentialStatusRegistry, to store: any GroupNodeAnchorStoring, holder: AnyObject?
    ) async throws {
        let anchorIdentity = store.anchorIdentity
        let saver = Saver(store: store)
        guard anchorIdentity.isEmpty == false,
              Bindings.shared.claim(registry, for: anchorIdentity, heldBy: holder, saver: saver) else {
            throw GroupNodeAnchorStoreError.registryBoundToAnotherStore
        }
        let key = ObjectIdentifier(registry)
        await registry.setHighWaterMarkSaver { marks in
            for bound in Bindings.shared.savers(for: key) {
                try bound.save(marks)
            }
        }
        do {
            try await load(registry, from: store, into: saver)
        } catch {
            if holder != nil {
                Bindings.shared.release(registry, anchorIdentity: anchorIdentity, saver: saver)
            }
            throw error
        }
    }

    private static func load(
        _ registry: CredentialStatusRegistry, from store: any GroupNodeAnchorStoring, into saver: Saver
    ) async throws {
        let stored: [String: CredentialStatusHighWaterMark]
        switch await store.load() {
        case .unavailable:
            throw GroupEntityRefused(.ledgerUnavailable)
        case .none:
            stored = [:]
        case .found(let anchor):
            stored = anchor.statusHighWaterMarks
        }
        await registry.restoreHighWaterMarkRecords(stored)
        let held = await registry.highWaterMarkRecords()
        // What the registry accepted before it was bound and the store does
        // not hold yet is stored now, before anything more is accepted.
        let ahead = held.filter { issuerDID, mark in
            guard let known = stored[issuerDID] else { return true }
            return mark.sequence > known.sequence
                || (mark.sequence == known.sequence && known.payloadHash == nil && mark.payloadHash != nil)
        }
        if ahead.isEmpty == false {
            do {
                try store.storeStatusHighWaterMarks(ahead)
            } catch {
                throw GroupEntityRefused(.ledgerUnavailable)
            }
        }
        saver.loaded(held)
    }
}
