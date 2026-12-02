// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

/// Why a Cell's stored owner could not be turned into a signing identity.
public enum CellSigningOwnerError: Error, Equatable, Sendable {
    /// The stored owner carries no signing public key to compare against.
    case ownerKeyMissing
    /// The vault holds no identity with the stored owner's UUID.
    case ownerNotInVault
    /// The vault's identity with that UUID has another signing key.
    case ownerKeyMismatch
    /// The identity the vault returned is not homed in that vault.
    case ownerVaultMismatch
    /// The vault could not sign a fresh challenge with the owner's key.
    case ownerControlUnproven
}

public extension GeneralCell {
    /// Returns the Cell owner as an identity that can sign, taken from `vault`.
    ///
    /// The stored owner is a public descriptor. This looks the same UUID up
    /// in `vault`, requires the same signing key, requires the identity to be
    /// homed in `vault`, and has the vault prove control of the key over a
    /// fresh challenge. It never creates an identity, never reads a process
    /// default, and never changes the Cell's stored owner.
    func requireSigningOwner(in vault: IdentityVaultProtocol) async throws -> Identity {
        let ownerReference = storedOwnerIdentity
        guard let ownerFingerprint = ownerReference.signingPublicKeyFingerprint else {
            throw CellSigningOwnerError.ownerKeyMissing
        }
        guard let candidate = await vault.identity(forUUID: ownerReference.uuid),
              candidate.uuid == ownerReference.uuid else {
            throw CellSigningOwnerError.ownerNotInVault
        }
        guard candidate.signingPublicKeyFingerprint == ownerFingerprint else {
            throw CellSigningOwnerError.ownerKeyMismatch
        }
        guard let vaultReference = await vault.identityVaultReference(),
              candidate.homeVaultReference == vaultReference else {
            throw CellSigningOwnerError.ownerVaultMismatch
        }
        guard await IdentitySigningChallenge.proveControl(
            of: candidate,
            domain: "GeneralCell",
            resource: "cell:\(uuid)",
            action: "require-signing-owner",
            audience: "GeneralCell"
        ) else {
            throw CellSigningOwnerError.ownerControlUnproven
        }
        return candidate
    }
}
