// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

/// purpose://candidate.entitetsutvidelse.status-list
///
/// A link admitted from a portable credential is known to this host only by
/// what the key showed it. Whether the entity still stands by the link is
/// known where the link was made. That host says so in a signed status list,
/// and this host uses an admitted link only while it holds a list that is
///
///  - signed by the status authority the entity's *owner key* pointed out,
///  - at most ten minutes old, and
///  - names the link's credential as valid.
///
/// The list names what is valid, not what is revoked. A key that has been
/// revoked could otherwise sign a new credential for yet another key, one the
/// anchor host never saw and so could never list as revoked. A credential the
/// anchor host does not know is simply not on the list.
///
/// Only the owner key can point out the authority. Any whole key may issue the
/// next link, so if any whole key could also name who vouches for links, a
/// revoked key could vouch for itself.
///
/// Links made by the ceremony on this host need no list: this host is where
/// they are revoked.
public struct EntityLinkStatusAuthority: Codable, Equatable, Sendable, CanonicalPayloadSignable {
    public var version: Int
    public var purpose: String
    /// The entity, by its owner key.
    public var ownerUUID: String
    /// The key that signs status lists for this entity.
    public var authority: IdentityPublicKeyDescriptor
    public var designatedAt: String
    /// By the owner key, over everything else.
    public var signature: Data?

    public init(ownerUUID: String, authority: IdentityPublicKeyDescriptor, designatedAt: String, signature: Data? = nil) {
        self.version = 1
        self.purpose = "designate_link_status_authority"
        self.ownerUUID = ownerUUID
        self.authority = authority
        self.designatedAt = designatedAt
        self.signature = signature
    }

    public func canonicalPayloadData() throws -> Data {
        try CanonicalPayloadEncoder.data(for: self, excludingTopLevelKeys: ["signature"])
    }
}

public struct EntityLinkStatusList: Codable, Equatable, Sendable, CanonicalPayloadSignable {
    public var version: Int
    public var purpose: String
    public var ownerUUID: String
    public var issuedAt: String
    /// The credentials the entity stands by right now, sorted.
    public var validCredentialIDs: [String]
    public var authorityUUID: String
    /// By the status authority, over everything else.
    public var signature: Data?

    public init(ownerUUID: String, issuedAt: String, validCredentialIDs: [String], authorityUUID: String, signature: Data? = nil) {
        self.version = 1
        self.purpose = "link_status_list"
        self.ownerUUID = ownerUUID
        self.issuedAt = issuedAt
        self.validCredentialIDs = validCredentialIDs.sorted()
        self.authorityUUID = authorityUUID
        self.signature = signature
    }

    public func canonicalPayloadData() throws -> Data {
        try CanonicalPayloadEncoder.data(for: self, excludingTopLevelKeys: ["signature"])
    }
}

/// What a host is handed: who vouches, and what they say now.
public struct EntityLinkStatusEnvelope: Codable, Equatable, Sendable {
    public var designation: EntityLinkStatusAuthority
    public var list: EntityLinkStatusList

    public init(designation: EntityLinkStatusAuthority, list: EntityLinkStatusList) {
        self.designation = designation
        self.list = list
    }
}

public enum EntityLinkStatusError: Error, Equatable, CustomStringConvertible {
    case ownerKeyUnknown
    case wrongEntity
    case malformed(String)
    case designationNotSignedByOwner
    case designationOlderThanHeld
    case listNotSignedByAuthority
    case listFromTheFuture
    case listTooOld
    case listOlderThanHeld
    case signingFailed

    public var code: String {
        switch self {
        case .ownerKeyUnknown: return "link_status_owner_key_unknown"
        case .wrongEntity: return "link_status_wrong_entity"
        case .malformed: return "link_status_malformed"
        case .designationNotSignedByOwner: return "link_status_authority_not_designated_by_owner"
        case .designationOlderThanHeld: return "link_status_authority_older_than_held"
        case .listNotSignedByAuthority: return "link_status_list_not_signed_by_authority"
        case .listFromTheFuture: return "link_status_list_from_the_future"
        case .listTooOld: return "link_status_list_too_old"
        case .listOlderThanHeld: return "link_status_list_older_than_held"
        case .signingFailed: return "link_status_signing_failed"
        }
    }

    public var description: String {
        if case let .malformed(field) = self { return "\(code): \(field)" }
        return code
    }
}

/// Why an admitted link is, or is not, usable on this host right now.
public enum EntityLinkStanding: Equatable, Sendable {
    /// Made by the ceremony on this host; needs no list.
    case madeHere
    case onFreshList
    /// No list, or the newest one this host holds is older than ten minutes.
    case noFreshList
    /// A fresh list that does not name the credential.
    case notOnList

    public var usable: Bool { self == .madeHere || self == .onFreshList }

    /// For the authorization decision when the link is not usable.
    public var reasonCode: String? {
        switch self {
        case .madeHere, .onFreshList: return nil
        case .noFreshList: return "linked_identity_status_list_stale"
        case .notOnList: return "linked_identity_not_on_status_list"
        }
    }
}

public enum EntityLinkStatus {
    /// A host uses an admitted link only while its status list is this fresh.
    public static let maxAge: TimeInterval = 600
    /// How far ahead of this host's clock a list may be dated.
    public static let clockSkew: TimeInterval = 60

    /// The owner points out who signs status lists for the entity. `owner`
    /// must be able to sign: this is done while the owner is present.
    public static func designate(
        authority: IdentityPublicKeyDescriptor, owner: Identity, now: Date = Date()
    ) async throws -> EntityLinkStatusAuthority {
        var designation = EntityLinkStatusAuthority(
            ownerUUID: owner.uuid, authority: authority, designatedAt: IdentityLinkProtocolService.iso8601(now))
        guard let signature = try await owner.sign(data: try designation.canonicalPayloadData()), signature.isEmpty == false else {
            throw EntityLinkStatusError.signingFailed
        }
        designation.signature = signature
        return designation
    }

    /// The status authority states which credentials the entity stands by now.
    public static func issue(
        ownerUUID: String, validCredentialIDs: [String], authority: Identity, now: Date = Date()
    ) async throws -> EntityLinkStatusList {
        var list = EntityLinkStatusList(
            ownerUUID: ownerUUID, issuedAt: IdentityLinkProtocolService.iso8601(now),
            validCredentialIDs: validCredentialIDs, authorityUUID: authority.uuid)
        guard let signature = try await authority.sign(data: try list.canonicalPayloadData()), signature.isEmpty == false else {
            throw EntityLinkStatusError.signingFailed
        }
        list.signature = signature
        return list
    }

    /// Verifies both signatures and the list's age against `now`. `ownerKey`
    /// is the owner key this host already knows; it is never taken from the
    /// envelope. Returns when the list was issued.
    @discardableResult
    public static func verify(
        _ envelope: EntityLinkStatusEnvelope, ownerKey: IdentityPublicKeyDescriptor, now: Date = Date()
    ) async throws -> Date {
        let designation = envelope.designation
        let list = envelope.list
        guard designation.version == 1, designation.purpose == "designate_link_status_authority" else {
            throw EntityLinkStatusError.malformed("designation")
        }
        guard list.version == 1, list.purpose == "link_status_list", list.validCredentialIDs == list.validCredentialIDs.sorted() else {
            throw EntityLinkStatusError.malformed("list")
        }
        guard designation.ownerUUID == ownerKey.uuid, list.ownerUUID == ownerKey.uuid else {
            throw EntityLinkStatusError.wrongEntity
        }
        guard ISO8601DateFormatter().date(from: designation.designatedAt) != nil else {
            throw EntityLinkStatusError.malformed("designatedAt")
        }
        guard let designationSignature = designation.signature, designationSignature.isEmpty == false,
              designation.authority.publicKey.isEmpty == false,
              (try? await verify(designationSignature, over: try designation.canonicalPayloadData(), by: ownerKey)) == true else {
            throw EntityLinkStatusError.designationNotSignedByOwner
        }
        guard list.authorityUUID == designation.authority.uuid,
              let listSignature = list.signature, listSignature.isEmpty == false,
              (try? await verify(listSignature, over: try list.canonicalPayloadData(), by: designation.authority)) == true else {
            throw EntityLinkStatusError.listNotSignedByAuthority
        }
        guard let issuedAt = ISO8601DateFormatter().date(from: list.issuedAt) else {
            throw EntityLinkStatusError.malformed("issuedAt")
        }
        guard issuedAt <= now.addingTimeInterval(clockSkew) else {
            throw EntityLinkStatusError.listFromTheFuture
        }
        guard now.timeIntervalSince(issuedAt) <= maxAge else {
            throw EntityLinkStatusError.listTooOld
        }
        return issuedAt
    }

    private static func verify(_ signature: Data, over payload: Data, by descriptor: IdentityPublicKeyDescriptor) async throws -> Bool {
        try await DIDIdentityVault().verifySignature(
            signature: signature, messageData: payload, for: descriptor.publicKey, curveType: descriptor.curveType)
    }
}
