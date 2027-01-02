// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

/// What a receiver may say about where an element came from.
public enum CellOriginVerdict: Equatable, Sendable {
    /// The cell signed it, the owner vouches for the cell, and the receiver has
    /// the owner's key on an entity of their own.
    case confirmed(cellUUID: String, ownerKeyFingerprint: String, entityReference: String)
    /// Everything is signed correctly, but the receiver does not know the owner.
    case unknownOwner(cellUUID: String, ownerKeyFingerprint: String)
    /// Nothing is known to be wrong, and nothing is confirmed.
    case unconfirmed(UnconfirmedReason)
    /// Someone or something changed it. Do not rely on the content.
    case mismatch(MismatchReason)

    public enum UnconfirmedReason: String, Sendable {
        case unsigned
        /// The cell signed with a key no owner has vouched for. The key itself
        /// is then unknown, so the signature cannot be checked either.
        case ownerHasNotVouched
        case ownershipExpired
        case ownershipRevoked
    }

    public enum MismatchReason: String, Sendable {
        case malformedProof
        case originIsAnotherCell
        case contentChanged
        case cellKey
        case cellSignature
        case ownerSignature
        /// The receiver already ties this cell to another owner key.
        case ownerChanged
    }

    public var isConfirmed: Bool {
        if case .confirmed = self { return true }
        return false
    }
}

public enum CellOriginVerifier {
    /// - Parameters:
    ///   - ownership: the statement, when the receiver keeps its own copy.
    ///     Otherwise the one that came with the element.
    ///   - revocations: those the receiver has seen. Invalid ones are ignored.
    ///   - expectedOwnerKeyFingerprint: the owner key the receiver already has
    ///     for this cell. Another owner then gives a mismatch, so nobody can
    ///     take over a cell's uuid.
    ///   - entityForOwnerKey: looks a key up among the receiver's OWN entities.
    ///     A key that only came with the message is never enough.
    public static func verify(
        _ element: FlowElement,
        ownership: CellOwnershipStatement? = nil,
        revocations: [CellOwnershipRevocation] = [],
        expectedOwnerKeyFingerprint: String? = nil,
        now: Date = Date(),
        entityForOwnerKey: (_ ownerKeyFingerprint: String) -> String?
    ) -> CellOriginVerdict {
        guard let proof = element.originProof else { return .unconfirmed(.unsigned) }
        guard proof.type == CellOriginProof.type, let signature = proof.cellSignature,
              let signingData = try? proof.signingData() else { return .mismatch(.malformedProof) }
        guard element.origin == proof.cellUUID else { return .mismatch(.originIsAnotherCell) }
        guard (try? FlowElementOriginHash.hash(of: element)) == proof.elementHash else {
            return .mismatch(.contentChanged)
        }
        guard let reference = proof.ownershipRef, let statement = ownership ?? proof.ownership else {
            return .unconfirmed(.ownerHasNotVouched)
        }
        guard statement.cellUUID == proof.cellUUID, (try? statement.reference()) == reference,
              statement.cellKeyFingerprint == proof.cellKeyFingerprint else { return .mismatch(.cellKey) }
        guard statement.hasValidSignature else { return .mismatch(.ownerSignature) }
        guard CellSigningKey.verify(signature, for: signingData, publicKey: statement.cellPublicKey) else {
            return .mismatch(.cellSignature)
        }
        let owner = statement.ownerKeyFingerprint
        if let expectedOwnerKeyFingerprint, expectedOwnerKeyFingerprint != owner {
            return .mismatch(.ownerChanged)
        }
        if revocations.contains(where: { $0.revokes(statement) }) { return .unconfirmed(.ownershipRevoked) }
        let skew = Int(IdentitySigningChallenge.allowedClockSkew * 1000)
        // The cell states its own time, so a time outside the vouching, or in
        // the future, is not confirmed.
        guard proof.signedAt >= statement.issuedAt - skew, proof.signedAt < statement.expiresAt,
              proof.signedAt <= now.originMilliseconds + skew else { return .unconfirmed(.ownershipExpired) }
        guard let entity = entityForOwnerKey(owner) else {
            return .unknownOwner(cellUUID: proof.cellUUID, ownerKeyFingerprint: owner)
        }
        return .confirmed(cellUUID: proof.cellUUID, ownerKeyFingerprint: owner, entityReference: entity)
    }
}
