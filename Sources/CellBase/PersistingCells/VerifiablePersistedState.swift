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
