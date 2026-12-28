// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

/// Keeps older state from landing on top of newer state for one stored Cell.
///
/// - Writes of the same Cell never overlap, from encoding to the finished file.
/// - A Cell read from storage becomes live only when nothing has been written
///   since it was read.
/// - Once a Cell has become live, an earlier copy of it can no longer write or
///   become live again.
///
/// Keeps a few words for each Cell stored or live in this process. Looking up a
/// UUID that was never stored keeps nothing.
final class StoredCellOrder {
    enum OrderError: Error { case replacedByNewerInstance }

    static let shared = StoredCellOrder()

    private struct WeakCell {
        weak var cell: AnyObject?
    }

    private final class Entry {
        var writes: UInt64 = 0
        weak var live: AnyObject?
        var hasHadLive = false
        /// Earlier live instances that someone still holds.
        var replaced = [WeakCell]()

        func isReplaced(_ cell: AnyObject) -> Bool {
            replaced.contains { $0.cell === cell }
        }
    }

    private final class Stripe {
        // Recursive: encoding a Cell may store another one.
        let lock = NSRecursiveLock()
        var entries = [String: Entry]()

        func entry(_ uuid: String) -> Entry {
            if let entry = entries[uuid] { return entry }
            let entry = Entry()
            entries[uuid] = entry
            return entry
        }
    }

    private let stripes = (0..<64).map { _ in Stripe() }

    private func stripe(_ uuid: String) -> Stripe {
        stripes[Int(UInt(bitPattern: uuid.hashValue) % UInt(stripes.count))]
    }

    private func withEntry<T>(_ uuid: String, _ body: (Entry) throws -> T) rethrows -> T {
        let stripe = stripe(uuid)
        return try stripe.lock.withLock { try body(stripe.entry(uuid)) }
    }

    /// Ask before reading, and pass the answer to `makeLive`.
    func writeCount(uuid: String) -> UInt64 {
        let stripe = stripe(uuid)
        return stripe.lock.withLock { stripe.entries[uuid]?.writes ?? 0 }
    }

    /// False when the Cell was read before the latest write, or when a newer
    /// instance has replaced it.
    func makeLive(_ cell: AnyObject, uuid: String, readAt writeCount: UInt64? = nil) -> Bool {
        withEntry(uuid) { entry in
            if let writeCount, writeCount != entry.writes { return false }
            if entry.isReplaced(cell) { return false }
            if let previous = entry.live, previous !== cell {
                entry.replaced.removeAll { $0.cell == nil }
                entry.replaced.append(WeakCell(cell: previous))
            }
            entry.live = cell
            entry.hasHadLive = true
            return true
        }
    }

    /// Throws when a newer instance has replaced `cell`. With `onlyIfNewest`, also
    /// when `cell` was never live and another instance has been.
    func write(_ cell: Any, uuid: String, onlyIfNewest: Bool, _ body: () throws -> Void) throws {
        try withEntry(uuid) { entry in
            let isOther = entry.hasHadLive && entry.live !== (cell as AnyObject)
            if entry.isReplaced(cell as AnyObject) || (onlyIfNewest && isOther) {
                throw OrderError.replacedByNewerInstance
            }
            defer { entry.writes += 1 }
            try body()
        }
    }
}
