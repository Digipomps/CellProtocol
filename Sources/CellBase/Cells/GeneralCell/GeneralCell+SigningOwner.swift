// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

/// Why a Cell's stored owner could not be turned into a signing identity.
public enum CellSigningOwnerError: Error, Equatable, Sendable {
    /// The stored owner carries no signing public key to compare against.
    case ownerKeyMissing
    /// The vault does not hold the stored owner's UUID with the stored
    /// owner's signing key.
    case ownerNotInVault
    /// The vault confirmed the owner but returned an identity with another
    /// UUID or signing key.
    case ownerKeyMismatch
    /// The identity the vault returned is not homed in that vault, or signs
    /// through another vault object than the one that was asked.
    case ownerVaultMismatch
    /// The vault could not sign a fresh challenge with the owner's key.
    case ownerControlUnproven
}

public extension GeneralCell {
    /// Returns the Cell owner as an identity that can sign through `vault`.
    ///
    /// The stored owner is a public descriptor. This asks `vault` whether it
    /// holds that UUID with that signing key, and only then looks the
    /// identity up, requires the same key again, requires the identity to be
    /// homed in `vault` and to sign through this very vault object, and has
    /// it sign a fresh challenge. `vault` must therefore be a reference type.
    ///
    /// It never asks the vault to create an identity, never reads a process
    /// default, and never changes the Cell's stored owner. The existence
    /// check comes first because `identity(forUUID:)` may repair a stored
    /// entry in some vaults; an owner the vault does not already hold with
    /// the right key never reaches that call.
    func requireSigningOwner(in vault: IdentityVaultProtocol) async throws -> Identity {
        let ownerReference = storedOwnerIdentity
        guard let ownerFingerprint = ownerReference.signingPublicKeyFingerprint else {
            throw CellSigningOwnerError.ownerKeyMissing
        }
        guard await vault.identityExistInVault(ownerReference) else {
            throw CellSigningOwnerError.ownerNotInVault
        }
        guard let candidate = await vault.identity(forUUID: ownerReference.uuid) else {
            throw CellSigningOwnerError.ownerNotInVault
        }
        guard candidate.uuid == ownerReference.uuid,
              candidate.signingPublicKeyFingerprint == ownerFingerprint else {
            throw CellSigningOwnerError.ownerKeyMismatch
        }
        guard let vaultReference = await vault.identityVaultReference(),
              candidate.homeVaultReference == vaultReference,
              let signingVault = candidate.identityVault,
              (signingVault as AnyObject) === (vault as AnyObject) else {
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
