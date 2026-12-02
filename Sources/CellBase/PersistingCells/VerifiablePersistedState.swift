// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

/// A Cell whose persisted state can be compared before and after a write.
///
/// `CellResolver.persistCellSnapshotVerified(_:)` asks the live Cell for its
/// digest, writes it, reloads it through storage and asks the reloaded
/// instance for its digest. The write is only reported as stored when the two
/// are equal.
///
/// Requirements for implementations:
/// - The digest covers exactly the state that `encode(to:)` writes and
///   `init(from:)` restores, in a canonical form (stable key order, no
///   timestamps taken at call time, no instance-local values).
/// - It must be computable on a freshly decoded instance, before runtime
///   readiness, because the read-back copy is never made runtime-ready.
/// - It is called synchronously from a dedicated thread; it must not depend
///   on the caller's actor or thread.
public protocol VerifiablePersistedState {
    func persistedStateDigest() throws -> Data
}

/// Why a verified persist did not result in a confirmed stored snapshot.
public enum CellPersistVerificationError: Error, Equatable {
    /// The Cell is not declared persistent.
    case cellNotPersistent
    /// The Cell does not conform to `VerifiablePersistedState`.
    case cellNotVerifiable
    /// The Cell is not Codable and can not be written.
    case cellNotCodable
    /// The Cell could not be made runtime-ready before the write.
    case runtimeNotReady(String)
    /// The resolver has no typed-cell storage.
    case storageNotConfigured
    /// The digest of the live Cell could not be computed.
    case digestFailed(String)
    /// Storage refused the write.
    case writeFailed(String)
    /// Storage holds no snapshot for the Cell after the write.
    case readBackMissing
    /// Storage could not load or decode the snapshot after the write.
    case readBackUnavailable
    /// The snapshot reloaded as something that can not be verified.
    case readBackNotVerifiable
    /// The digest of the reloaded snapshot could not be computed.
    case readBackDigestFailed(String)
    /// The reloaded snapshot does not match the state that was written.
    case digestMismatch(expected: Data, stored: Data)
}

public extension CellPersistVerificationError {
    /// Whether the stored snapshot can differ from what it was before the
    /// call that threw this error.
    ///
    /// `false`: the call stopped before the write, or storage refused the
    /// write. The previous snapshot, or the absence of one, is what storage
    /// had before. For `writeFailed` this relies on the storage replacing a
    /// snapshot atomically, as the file storages do.
    ///
    /// `true`: storage accepted the write and the read-back did not confirm
    /// it. Storage may hold the new state, the previous state or something
    /// else, and it is not restored. A caller that refuses or rolls back its
    /// mutation must persist the state it keeps once more, and must treat the
    /// stored snapshot as unconfirmed until a verified persist has returned.
    var storedSnapshotMayHaveBeenReplaced: Bool {
        switch self {
        case .cellNotPersistent, .cellNotVerifiable, .cellNotCodable, .runtimeNotReady,
             .storageNotConfigured, .digestFailed, .writeFailed:
            return false
        case .readBackMissing, .readBackUnavailable, .readBackNotVerifiable,
             .readBackDigestFailed, .digestMismatch:
            return true
        }
    }
}
