// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

// The check a consumer makes right before a write that relies on a group's
// role credential: is this credential, from this group, still good now?
//
// The consumer names the group it trusts (anchor) and the key it trusts for
// it (issuer DID), as its own configuration holds them; nothing is taken from
// the credential for that. The answer is valid only when all of this holds:
//   - the credential is an organization role credential of that anchor,
//     issued under that DID and signed by its key;
//   - it is in force now: issued no later than now (with a small allowance
//     for clocks that differ between nodes), and its signed `validUntil`
//     has not passed;
//   - the node mirrors a status list for that DID, signed by it, for that
//     same anchor (a list another group signed for its own DID is never the
//     list of this one);
//   - the mirror is fresh;
//   - the list does not revoke the credential.
// Anything else fails closed, with the reason. The list's sequence is given
// with every answer where a list is held, so a consumer can log which list
// it decided on.

/// Why a credential is, or is not, good to act on now.
public enum GroupCredentialStatusDecision: String, Equatable, Sendable, CaseIterable {
    case valid
    case revoked
    /// No mirrored list for the issuer, or it is older than allowed.
    case unknown
    /// The credential's issuer is not the DID the consumer trusts for the
    /// group, or its signature does not verify under that DID's key.
    case issuerMismatch
    /// The credential, or the mirrored list, is for another group.
    case anchorMismatch
    /// The credential is not an organization role credential, has no id,
    /// or has no `validUntil` this check can read.
    case notARoleCredential
    /// The credential's signed `validUntil` has passed. Expiry ends a role
    /// without a revocation.
    case expired
    /// The credential says it was issued later than now.
    case notYetValid
}

public struct GroupCredentialStatus: Equatable, Sendable {
    public let decision: GroupCredentialStatusDecision
    /// The sequence of the mirrored list the decision used, when one is held.
    public let sequence: Int?
    /// Seconds since the mirror last accepted or refreshed that list.
    public let age: TimeInterval?

    public var isValid: Bool { decision == .valid }
}

public enum GroupCredentialStatusCheck {
    /// How far a credential's issuance date may lie ahead of the checking
    /// node's clock, for clocks that differ between nodes.
    public static let issuanceClockAllowance: TimeInterval = 300

    /// Checks `credential` against the mirrored status list of the group
    /// `anchor` whose credentials `issuerDID` signs.
    ///
    /// - Parameters:
    ///   - registry: The node's mirror. The process's own by default.
    ///   - maximumAge: How old the mirror may be, in seconds.
    public static func check(
        _ credential: VCClaim,
        anchor: GroupAnchor,
        issuerDID: String,
        registry: CredentialStatusRegistry = .shared,
        now: Date = Date(),
        maximumAge: TimeInterval = CredentialStatusRegistry.defaultMaximumAge
    ) async -> GroupCredentialStatus {
        func answer(_ decision: GroupCredentialStatusDecision, _ detail: CredentialStatusDetail? = nil) -> GroupCredentialStatus {
            GroupCredentialStatus(decision: decision, sequence: detail?.sequence, age: detail?.age)
        }
        guard credential.type.contains(OrganizationRoleCredential.genericType),
              credential.id.isEmpty == false else {
            return answer(.notARoleCredential)
        }
        guard case .string(let organization)? = credential.credentialSubject[OrganizationRoleCredential.Field.organization],
              organization == anchor.id else {
            return answer(.anchorMismatch)
        }
        guard issuer(of: credential) == issuerDID,
              let material = try? DIDKeyParser.extractPublicKeyAndDID(from: issuerDID),
              (try? await credential.verify(issuer: material.publicKey, curveType: material.curveType)) == true else {
            return answer(.issuerMismatch)
        }
        // In force now. Read after the signature, so the dates are the
        // issuer's.
        guard case .string(let until)? = credential.credentialSubject[OrganizationRoleCredential.Field.validUntil],
              let end = validUntil(until) else {
            return answer(.notARoleCredential)
        }
        guard now <= end else {
            return answer(.expired)
        }
        guard credential.issuanceDate <= now.addingTimeInterval(issuanceClockAllowance) else {
            return answer(.notYetValid)
        }
        let detail = await registry.statusDetail(
            issuerDID: issuerDID, credentialID: credential.id, now: now, maximumAge: maximumAge)
        guard let listAnchor = detail.organizationAnchorID else {
            return answer(.unknown, detail)
        }
        guard listAnchor == anchor.id else {
            return answer(.anchorMismatch, detail)
        }
        switch detail.decision {
        case .valid: return answer(.valid, detail)
        case .revoked: return answer(.revoked, detail)
        case .unknown: return answer(.unknown, detail)
        }
    }

    /// The last instant `text` allows. ISO 8601 with a time is taken as it
    /// is. A bare date (`2027-06-30`) names no time zone, and is taken as
    /// the first instant of that day in UTC: a bare date never lets a role
    /// run past the day it names. Anything else is not read.
    static func validUntil(_ text: String) -> Date? {
        if let instant = ISO8601DateFormatter().date(from: text) {
            return instant
        }
        let day = ISO8601DateFormatter()
        day.formatOptions = [.withFullDate]
        return day.date(from: text)
    }

    private static func issuer(of credential: VCClaim) -> String? {
        switch credential.issuer {
        case .reference(let did):
            return did
        case .embedded(let object):
            if case .string(let did)? = object["id"] { return did }
            return nil
        }
    }
}
