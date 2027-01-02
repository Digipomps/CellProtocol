// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

/// The cell's signature on one flow element. Optional on `FlowElement`; a
/// receiver that does not know it reads the element as before.
///
/// It says which cell sent the element. It is not the owner's signature, does
/// not show that the owner has seen the content, and grants no rights.
public struct CellOriginProof: Codable, Equatable, Sendable {
    public static let type = "haven.cell-origin.v1"

    public var type: String
    public var cellUUID: String
    public var cellKeyFingerprint: String
    public var elementHash: String
    /// Milliseconds since 1970, as claimed by the cell.
    public var signedAt: Int
    /// `CellOwnershipStatement.reference()`, or nil when no owner has vouched.
    public var ownershipRef: String?
    public var cellSignature: Data?
    /// The statement itself, so a receiver can check the element without asking
    /// the cell. Not covered by the cell's signature; `ownershipRef` is.
    public var ownership: CellOwnershipStatement?

    func signingData() throws -> Data {
        var unsigned = self
        unsigned.cellSignature = nil
        unsigned.ownership = nil
        return try JCSCanonicalizer.canonicalize(unsigned)
    }
}

/// Signs what one cell emits. It is bound to the cell's uuid through its key and
/// cannot sign for another cell.
public struct CellOriginSigner: Sendable {
    private let key: CellSigningKey
    private let ownership: CellOwnershipStatement?
    private let ownershipRef: String?

    public init(key: CellSigningKey, ownership: CellOwnershipStatement?) throws {
        if let ownership {
            guard ownership.cellUUID == key.cellUUID, ownership.cellPublicKey == key.publicKey else {
                throw CellOriginError.statementNotForThisCell
            }
            guard ownership.hasValidSignature else { throw CellOriginError.invalidStatement }
        }
        self.key = key
        self.ownership = ownership
        ownershipRef = try ownership?.reference()
    }

    public var cellUUID: String { key.cellUUID }

    /// The element as sent by this cell: origin is this cell, and any earlier
    /// proof is replaced. Throws when the content cannot survive the wire.
    public func sign(_ element: FlowElement, at date: Date = Date()) throws -> FlowElement {
        var signed = element
        signed.origin = key.cellUUID
        signed.originProof = nil
        var proof = CellOriginProof(
            type: CellOriginProof.type,
            cellUUID: key.cellUUID,
            cellKeyFingerprint: key.fingerprint,
            elementHash: try FlowElementOriginHash.hashSurvivingWire(of: signed),
            signedAt: date.originMilliseconds,
            ownershipRef: ownershipRef
        )
        proof.cellSignature = try key.signature(for: try proof.signingData())
        proof.ownership = ownership
        signed.originProof = proof
        return signed
    }
}
