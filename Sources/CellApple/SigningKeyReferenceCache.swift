// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import Security

/// Synchronous key creation also runs outside IdentityVault. Mark both ends of
/// those mutations so an in-flight lookup cannot publish an obsolete handle.
enum SigningKeyMutations {
    private static let lock = NSLock()
    private static var revisions: [String: UInt64] = [:]
    private static var writers: [String: Int] = [:]

    static func revision(for tag: String) throws -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        guard writers[tag, default: 0] == 0 else {
            throw SigningKeyCacheError.keyChanged
        }
        return revisions[tag, default: 0]
    }

    static func begin(_ tag: String) {
        lock.lock()
        defer { lock.unlock() }
        revisions[tag, default: 0] &+= 1
        writers[tag, default: 0] += 1
    }

    static func end(_ tag: String) {
        lock.lock()
        defer { lock.unlock() }
        revisions[tag, default: 0] &+= 1
        writers[tag, default: 0] -= 1
    }
}

enum SigningKeyCacheError: Error {
    case keyChanged
    case publicKeyUnavailable
}

/// Owned by one vault actor. Stores handles and public bytes, never private
/// representations. Missing items and errors are deliberately not cached.
struct SigningKeyReferenceCache {
    struct Entry {
        let key: SecKey
        let publicKey: Data
        let revision: UInt64
    }

    private var entries: [String: Entry] = [:]
    private(set) var readCount = 0
    var count: Int { entries.count }

    mutating func removeAll() { entries.removeAll() }
    mutating func remove(_ tag: String) { entries.removeValue(forKey: tag) }

    mutating func entry(
        for tag: String,
        read: () throws -> SecKey?
    ) throws -> Entry? {
        let revision = try SigningKeyMutations.revision(for: tag)
        if let entry = entries[tag], entry.revision == revision {
            return entry
        }
        entries.removeValue(forKey: tag)
        readCount += 1
        guard let key = try read() else { return nil }
        guard let publicKey = SecKeyCopyPublicKey(key),
              let bytes = SecKeyCopyExternalRepresentation(publicKey, nil) as Data? else {
            throw SigningKeyCacheError.publicKeyUnavailable
        }
        guard try SigningKeyMutations.revision(for: tag) == revision else {
            throw SigningKeyCacheError.keyChanged
        }
        let entry = Entry(key: key, publicKey: bytes, revision: revision)
        entries[tag] = entry
        return entry
    }
}
