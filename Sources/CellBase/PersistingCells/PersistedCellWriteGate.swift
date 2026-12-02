// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

/// Serialises the writers of one persisted Cell.
///
/// A persist encodes the Cell and then replaces the stored snapshot. Two
/// writers of the same uuid that overlap can leave the older encoding in
/// storage. Every resolver write of a Cell snapshot takes the gate for that
/// uuid, so the snapshot that was encoded last is the one that stays, and a
/// verified persist reads back what it wrote itself.
///
/// The gate is process-wide because a uuid names one stored snapshot no
/// matter which resolver writes it. It blocks the calling thread and must
/// only be held around synchronous storage work.
final class PersistedCellWriteGate: @unchecked Sendable {
    static let shared = PersistedCellWriteGate()

    private final class Entry {
        let lock = NSLock()
        var users = 0
    }

    private let tableLock = NSLock()
    private var entries = [String: Entry]()

    func withExclusiveAccess<T>(uuid: String, _ body: () throws -> T) rethrows -> T {
        let entry = checkOut(uuid)
        entry.lock.lock()
        defer {
            entry.lock.unlock()
            checkIn(uuid)
        }
        return try body()
    }

    private func checkOut(_ uuid: String) -> Entry {
        tableLock.lock()
        defer { tableLock.unlock() }
        let entry = entries[uuid] ?? Entry()
        entry.users += 1
        entries[uuid] = entry
        return entry
    }

    private func checkIn(_ uuid: String) {
        tableLock.lock()
        defer { tableLock.unlock() }
        guard let entry = entries[uuid] else { return }
        entry.users -= 1
        if entry.users == 0 {
            entries[uuid] = nil
        }
    }
}
