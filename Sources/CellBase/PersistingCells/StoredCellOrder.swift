// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

/// Keeps older state from landing on top of newer state for one stored Cell.
///
/// - Writes of the same Cell never overlap, from encoding to the finished file.
/// - A Cell read from storage becomes live only when nothing has been written
///   since it was read.
/// - Once a Cell has become live, an earlier copy of it can no longer write.
final class StoredCellOrder {
    enum OrderError: Error { case replacedByNewerInstance }

    static let shared = StoredCellOrder()

    private final class Entry {
        var writes: UInt64 = 0
        weak var live: AnyObject?
        var hasHadLive = false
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

    private func withEntry<T>(_ uuid: String, _ body: (Entry) throws -> T) rethrows -> T {
        let stripe = stripes[Int(UInt(bitPattern: uuid.hashValue) % UInt(stripes.count))]
        return try stripe.lock.withLock { try body(stripe.entry(uuid)) }
    }

    /// Ask before reading, and pass the answer to `makeLive`.
    func writeCount(uuid: String) -> UInt64 {
        withEntry(uuid) { $0.writes }
    }

    /// False when the Cell was read before the latest write.
    func makeLive(_ cell: AnyObject, uuid: String, readAt writeCount: UInt64? = nil) -> Bool {
        withEntry(uuid) { entry in
            if let writeCount, writeCount != entry.writes { return false }
            entry.live = cell
            entry.hasHadLive = true
            return true
        }
    }

    /// With `onlyIfNewest`, throws when another instance has become live since `cell` was.
    func write(_ cell: Any, uuid: String, onlyIfNewest: Bool, _ body: () throws -> Void) throws {
        try withEntry(uuid) { entry in
            if onlyIfNewest, entry.hasHadLive, entry.live !== (cell as AnyObject) {
                throw OrderError.replacedByNewerInstance
            }
            defer { entry.writes += 1 }
            try body()
        }
    }
}
