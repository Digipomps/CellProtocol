// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

/// The owner's identity vouches once for a cell: this key belongs to this cell,
/// and I own it. The cell's key signs the flow, the owner's key signs only this.
///
/// A valid signature proves who signed. It does not by itself make the owner
/// someone the receiver knows; see `CellOriginVerifier`.
public struct CellOwnershipStatement: Codable, Equatable, Sendable {
    public static let type = "haven.cell-ownership.v1"
    public static let defaultValidity: TimeInterval = 365 * 24 * 60 * 60

    public var type: String
    public var cellUUID: String
    public var cellPublicKey: Data
    public var ownerIdentityUUID: String
    public var ownerPublicKey: Data
    public var ownerKeyAlgorithm: CurveAlgorithm
    public var ownerKeyCurve: CurveType
    /// Milliseconds since 1970, so every runtime writes the same number.
    public var issuedAt: Int
    public var expiresAt: Int
    public var ownerSignature: Data?

    /// Same form as `Identity.signingPublicKeyFingerprint`.
    public var ownerKeyFingerprint: String {
        [ownerKeyAlgorithm.rawValue, ownerKeyCurve.rawValue, ownerPublicKey.base64EncodedString()].joined(separator: ":")
    }

    public var cellKeyFingerprint: String { CellSigningKey.fingerprint(ofPublicKey: cellPublicKey) }

    /// An unsigned statement. An owner whose key is on their own device gets this,
    /// signs `signingData()` there and hands the result back. A bridge never
    /// signs it: `BridgeIdentityVault` refuses everything but login challenges.
    public init(cellUUID: String, cellPublicKey: Data, owner: Identity,
                issuedAt: Date = Date(), validity: TimeInterval = Self.defaultValidity) throws {
        guard let key = IdentityPublicKeySignatureVerifier.descriptor(for: owner) else {
            throw CellOriginError.ownerHasNoSigningKey
        }
        type = Self.type
        self.cellUUID = cellUUID
        self.cellPublicKey = cellPublicKey
        ownerIdentityUUID = owner.uuid
        ownerPublicKey = key.publicKey
        ownerKeyAlgorithm = key.algorithm
        ownerKeyCurve = key.curveType
        self.issuedAt = issuedAt.originMilliseconds
        expiresAt = issuedAt.addingTimeInterval(validity).originMilliseconds
    }

    public func signingData() throws -> Data {
        var unsigned = self
        unsigned.ownerSignature = nil
        return try JCSCanonicalizer.canonicalize(unsigned)
    }

    /// Lowercase hex SHA-256 of the signed bytes. What a proof points to.
    public func reference() throws -> String { FlowHasher.sha256Hex(try signingData()) }

    public func signed(by owner: Identity) async throws -> CellOwnershipStatement {
        guard owner.uuid == ownerIdentityUUID, owner.signingPublicKeyFingerprint == ownerKeyFingerprint else {
            throw CellOriginError.ownerMismatch
        }
        var signed = self
        signed.ownerSignature = try await owner.sign(data: try signingData())
        guard signed.hasValidSignature else { throw CellOriginError.signingFailed }
        return signed
    }

    public var hasValidSignature: Bool {
        guard type == Self.type, cellPublicKey.count == 32, expiresAt > issuedAt,
              let ownerSignature, let data = try? signingData() else { return false }
        return verifyOwner(ownerSignature, for: data)
    }

    func verifyOwner(_ signature: Data, for data: Data) -> Bool {
        IdentityPublicKeySignatureVerifier.verify(signature: signature, messageData: data, descriptor:
            IdentityPublicKeyDescriptor(uuid: ownerIdentityUUID, displayName: "", publicKey: ownerPublicKey,
                                        algorithm: ownerKeyAlgorithm, curveType: ownerKeyCurve))
    }
}

/// The same owner takes the vouching back. From then on nothing signed with that
/// cell key is confirmed, whatever time the signature claims.
public struct CellOwnershipRevocation: Codable, Equatable, Sendable {
    public static let type = "haven.cell-ownership-revocation.v1"

    public var type: String
    public var ownershipRef: String
    public var revokedAt: Int
    public var ownerSignature: Data?

    public init(of statement: CellOwnershipStatement, by owner: Identity, at date: Date = Date()) async throws {
        guard owner.uuid == statement.ownerIdentityUUID,
              owner.signingPublicKeyFingerprint == statement.ownerKeyFingerprint else {
            throw CellOriginError.ownerMismatch
        }
        type = Self.type
        ownershipRef = try statement.reference()
        revokedAt = date.originMilliseconds
        ownerSignature = try await owner.sign(data: try signingData())
        guard revokes(statement) else { throw CellOriginError.signingFailed }
    }

    public func signingData() throws -> Data {
        var unsigned = self
        unsigned.ownerSignature = nil
        return try JCSCanonicalizer.canonicalize(unsigned)
    }

    /// Only the owner who signed the statement can revoke it.
    public func revokes(_ statement: CellOwnershipStatement) -> Bool {
        guard type == Self.type, let ownerSignature, let data = try? signingData(),
              (try? statement.reference()) == ownershipRef else { return false }
        return statement.verifyOwner(ownerSignature, for: data)
    }
}

extension Date {
    var originMilliseconds: Int { Int((timeIntervalSince1970 * 1000).rounded()) }
}
