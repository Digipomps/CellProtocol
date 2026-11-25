// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

/// purpose://candidate.entitetsutvidelse.credential-admits
///
/// A key that was linked into its entity on one host carries the proof to the
/// next: the `SameEntityIdentityLinkCredential` it was issued, and a fresh
/// presentation signed with its own key over a challenge this host chose.
/// The host admits it only when all of this holds:
///
/// 1. The credential is signed by a key that already is the entity on this
///    host: the owner key, or a key with a whole same-entity link here.
/// 2. The link is whole, bound to the local anchor, approved for this host's
///    identity domain, and not expired.
/// 3. The presenter proves the linked key, over this host's challenge and
///    domain. A copied credential without the private key admits nothing.
///
/// Admission adds one record to the host registry. It grants nothing beyond
/// what a link made on this host grants, and it ends when the credential does.
public enum EntityLinkAdmissionError: Error, Equatable, CustomStringConvertible {
    case notASameEntityCredential
    case issuerMismatch
    case issuerIsNotTheEntity(String)
    case invalidCredentialSignature
    case invalidCredentialSubject(String)
    case linkIsNotWhole
    case notBoundToLocalAnchor
    case domainNotApproved(String)
    case expired(String)
    case holderMismatch
    case invalidPresentation
    case sameKeyOnBothSides

    /// Stable code first, for the refusal table and the other runtimes.
    public var code: String {
        switch self {
        case .notASameEntityCredential: return "link_credential_wrong_type"
        case .issuerMismatch: return "link_credential_issuer_mismatch"
        case .issuerIsNotTheEntity: return "link_credential_issuer_is_not_the_entity"
        case .invalidCredentialSignature: return "link_credential_signature_invalid"
        case .invalidCredentialSubject: return "link_credential_subject_invalid"
        case .linkIsNotWhole: return "link_credential_not_whole"
        case .notBoundToLocalAnchor: return "link_credential_not_bound_to_anchor"
        case .domainNotApproved: return "link_credential_domain_not_approved"
        case .expired: return "link_credential_expired"
        case .holderMismatch: return "link_presentation_holder_mismatch"
        case .invalidPresentation: return "link_presentation_invalid"
        case .sameKeyOnBothSides: return "link_credential_same_key_on_both_sides"
        }
    }

    public var description: String {
        switch self {
        case .issuerIsNotTheEntity(let uuid): return "\(code): \(uuid) is neither the owner nor a whole same-entity link on this host"
        case .invalidCredentialSubject(let field): return "\(code): \(field)"
        case .domainNotApproved(let domain): return "\(code): \(domain)"
        case .expired(let at): return "\(code): \(at)"
        default: return code
        }
    }
}

/// What the host expects of the presentation. The host sets these itself;
/// they are never read from what the presenter sent.
public struct EntityLinkAdmissionPolicy: Sendable {
    public var presentationChallenge: Data
    public var presentationDomain: String

    public init(presentationChallenge: Data, presentationDomain: String) {
        self.presentationChallenge = presentationChallenge
        self.presentationDomain = presentationDomain
    }
}

public struct EntityLinkAdmissionResult: Equatable, Sendable {
    public var record: IdentityLinkRecord
    public var credentialID: String
    public var presentationID: String
}

public enum EntityLinkAdmission {
    public static let admittedLinkIDPrefix = "admitted-"

    /// The link ID an admitted credential gets on every host: one credential, one link.
    public static func linkID(forCredentialID credentialID: String) -> String {
        admittedLinkIDPrefix + credentialID
    }

    /// Verifies without registering. Use `admit` to make the link usable here.
    public static func verify(
        credential: VCClaim,
        presentation: VCPresentation,
        issuer: IdentityPublicKeyDescriptor,
        owner: Identity,
        identityDomain: String,
        policy: EntityLinkAdmissionPolicy,
        registry: IdentityLinkRegistry = .shared,
        now: Date = Date()
    ) async throws -> EntityLinkAdmissionResult {
        guard credential.type.contains("SameEntityIdentityLinkCredential") else {
            throw EntityLinkAdmissionError.notASameEntityCredential
        }
        guard case let .reference(issuerDID) = credential.issuer,
              let expectedIssuerDID = try? IdentityLinkProtocolService.did(for: issuer),
              issuerDID == expectedIssuerDID else {
            throw EntityLinkAdmissionError.issuerMismatch
        }
        // Who signed it decides everything else, so it is decided first, from
        // this host's own knowledge of the entity.
        guard await EntityAnchorLinkGuard.belongsToEntity(
            issuer, owner: owner, identityDomain: identityDomain, registry: registry
        ) else {
            throw EntityLinkAdmissionError.issuerIsNotTheEntity(issuer.uuid)
        }
        let issuerIdentity = IdentityLinkProtocolService.identity(from: issuer)
        guard (try? await credential.verify(issuer: issuerIdentity)) == true else {
            throw EntityLinkAdmissionError.invalidCredentialSignature
        }

        let subject: SameEntityIdentityLinkCredentialSubject
        do {
            subject = try IdentityLinkProtocolService.decodeObject(credential.credentialSubject)
        } catch {
            throw EntityLinkAdmissionError.invalidCredentialSubject("credentialSubject")
        }
        guard subject.linkType == "same_entity" else {
            throw EntityLinkAdmissionError.invalidCredentialSubject("linkType")
        }
        let linked = subject.linkedIdentity
        guard linked.uuid.isEmpty == false, linked.publicKey.isEmpty == false,
              let linkedDID = try? IdentityLinkProtocolService.did(for: linked),
              subject.id == linkedDID else {
            throw EntityLinkAdmissionError.invalidCredentialSubject("linkedIdentity")
        }
        guard (linked.uuid == issuer.uuid && linked.publicKey == issuer.publicKey) == false else {
            throw EntityLinkAdmissionError.sameKeyOnBothSides
        }
        guard IdentityLinkScope.grantsSameEntity(subject.approvedScopes) else {
            throw EntityLinkAdmissionError.linkIsNotWhole
        }
        guard subject.entityBinding.mode == .localEntityAnchor else {
            throw EntityLinkAdmissionError.notBoundToLocalAnchor
        }
        guard subject.approvedDomains.contains(identityDomain) else {
            throw EntityLinkAdmissionError.domainNotApproved(identityDomain)
        }
        guard let validUntil = ISO8601DateFormatter().date(from: subject.validUntil) else {
            throw EntityLinkAdmissionError.invalidCredentialSubject("validUntil")
        }
        guard validUntil >= now else {
            throw EntityLinkAdmissionError.expired(subject.validUntil)
        }

        guard presentation.type.contains("SameEntityIdentityLinkPresentation"),
              presentation.verifiableCredential?.contains(where: { $0.id == credential.id }) == true,
              let holderBinding = presentation.holderBinding,
              holderBinding.uuid == linked.uuid,
              holderBinding.publicKey == linked.publicKey,
              holderBinding.algorithm == linked.algorithm,
              holderBinding.curveType == linked.curveType,
              case let .reference(holderDID) = presentation.holder,
              holderDID == linkedDID else {
            throw EntityLinkAdmissionError.holderMismatch
        }
        guard (try? await presentation.verifyHolderProof(
            expectedChallenge: policy.presentationChallenge,
            expectedDomain: policy.presentationDomain
        )) == true else {
            throw EntityLinkAdmissionError.invalidPresentation
        }

        let record = IdentityLinkRecord(
            linkID: linkID(forCredentialID: credential.id),
            entityBinding: subject.entityBinding,
            linkedIdentity: linked,
            approvedDomains: subject.approvedDomains,
            approvedIdentityContexts: subject.approvedIdentityContexts,
            approvedScopes: subject.approvedScopes,
            issuerIdentityUUID: issuer.uuid,
            issuerType: .existingDevice,
            status: .active,
            linkedAt: IdentityLinkProtocolService.iso8601(now),
            revocationReference: subject.revocationReference,
            validUntil: subject.validUntil
        )
        return EntityLinkAdmissionResult(record: record, credentialID: credential.id, presentationID: presentation.id)
    }

    /// Verifies and makes the link usable on this host until the credential expires.
    @discardableResult
    public static func admit(
        credential: VCClaim,
        presentation: VCPresentation,
        issuer: IdentityPublicKeyDescriptor,
        owner: Identity,
        identityDomain: String,
        policy: EntityLinkAdmissionPolicy,
        registry: IdentityLinkRegistry = .shared,
        now: Date = Date()
    ) async throws -> EntityLinkAdmissionResult {
        let result = try await verify(
            credential: credential, presentation: presentation, issuer: issuer, owner: owner,
            identityDomain: identityDomain, policy: policy, registry: registry, now: now
        )
        await registry.admit(ownerUUID: owner.uuid, record: result.record)
        return result
    }
}
