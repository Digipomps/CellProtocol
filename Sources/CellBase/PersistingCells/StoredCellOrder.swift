// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

/// Keeps older state from landing on top of newer state for one stored Cell.
///
/// - Writes of the same Cell never overlap, from encoding to the finished file.
/// - A Cell read from storage can become live only while nothing newer has been
///   written, whoever read it.
/// - Once a Cell has become live, an earlier copy of it can no longer write or
///   become live again.
///
/// Keeps a few words for each stored Cell this process has read, written or had
/// live. Looking up a UUID that was never stored keeps nothing.
final class StoredCellOrder {
    enum OrderError: Error { case replacedByNewerInstance }

    static let shared = StoredCellOrder()

    /// An instance that is not live, and the last write it includes.
    private struct Copy {
        weak var cell: AnyObject?
        /// Nil once a newer instance has replaced it. It is then outdated for good.
        var includes: UInt64?
    }

    private final class Entry {
        var lastWrite: UInt64 = 0
        weak var live: AnyObject?
        var hasHadLive = false
        private var copies = [Copy]()

        func note(_ cell: AnyObject, includes: UInt64?) {
            copies.removeAll { $0.cell == nil || $0.cell === cell }
            copies.append(Copy(cell: cell, includes: includes))
        }

        func forget(_ cell: AnyObject) {
            copies.removeAll { $0.cell == nil || $0.cell === cell }
        }

        func copy(_ cell: AnyObject) -> Copy? {
            copies.first { $0.cell === cell }
        }

        func isReplaced(_ cell: AnyObject) -> Bool {
            copy(cell).map { $0.includes == nil } ?? false
        }
    }

    private final class Stripe {
        // Recursive: encoding a Cell may store another one.
        let lock = NSRecursiveLock()
        var entries = [String: Entry]()
    }

    private let stripes = (0..<64).map { _ in Stripe() }
    private let countLock = NSLock()
    private var count: UInt64 = 0

    private func withEntry<T>(_ uuid: String, _ body: (Entry) throws -> T) rethrows -> T {
        let stripe = stripes[Int(UInt(bitPattern: uuid.hashValue) % UInt(stripes.count))]
        return try stripe.lock.withLock {
            let entry = stripe.entries[uuid] ?? Entry()
            stripe.entries[uuid] = entry
            return try body(entry)
        }
    }

    /// Reads a Cell and remembers how new it is.
    func read(_ body: () throws -> Emit) rethrows -> Emit {
        let before = countLock.withLock { count }
        let cell = try body()
        withEntry(cell.uuid) { $0.note(cell, includes: before) }
        return cell
    }

    /// False when `cell` was read before the latest write, or when a newer
    /// instance has replaced it.
    func makeLive(_ cell: AnyObject, uuid: String) -> Bool {
        withEntry(uuid) { entry in
            if let copy = entry.copy(cell) {
                guard let includes = copy.includes, includes >= entry.lastWrite else { return false }
                entry.forget(cell)
            }
            if let previous = entry.live, previous !== cell {
                entry.note(previous, includes: nil)
            }
            entry.live = cell
            entry.hasHadLive = true
            return true
        }
    }

    /// Throws when a newer instance has replaced `cell`. With `onlyIfNewest`, also
    /// when `cell` was read before the latest write, or was never live and
    /// another instance has been.
    func write(_ cell: Any, uuid: String, onlyIfNewest: Bool, _ body: () throws -> Void) throws {
        let cell = cell as AnyObject
        try withEntry(uuid) { entry in
            let copy = entry.copy(cell)
            let isOutdated = copy.map { ($0.includes ?? 0) < entry.lastWrite } ?? false
            let isOther = entry.hasHadLive && entry.live !== cell
            if entry.isReplaced(cell) || (onlyIfNewest && (isOutdated || isOther)) {
                throw OrderError.replacedByNewerInstance
            }
            let result = Result { try body() }
            // Also after a failure: what is on disk is then unknown.
            entry.lastWrite = countLock.withLock {
                count += 1
                return count
            }
            // A failed write leaves the newest copy as new as before.
            if copy != nil, !isOutdated || (try? result.get()) != nil {
                entry.note(cell, includes: entry.lastWrite)
            }
            try result.get()
        }
    }
}
