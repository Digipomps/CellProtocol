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
    case unknownOrExpiredChallenge
    case tooManyPendingChallenges
    case missingFreshAuthEvidence
    case invalidFreshAuthEvidence(String)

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
        case .unknownOrExpiredChallenge: return "link_admission_challenge_unknown_or_expired"
        case .tooManyPendingChallenges: return "link_admission_too_many_pending_challenges"
        case .missingFreshAuthEvidence: return "link_credential_fresh_auth_missing"
        case .invalidFreshAuthEvidence: return "link_credential_fresh_auth_invalid"
        }
    }

    public var description: String {
        switch self {
        case .issuerIsNotTheEntity(let uuid): return "\(code): \(uuid) is neither the owner nor a whole same-entity link on this host"
        case .invalidCredentialSubject(let field): return "\(code): \(field)"
        case .domainNotApproved(let domain): return "\(code): \(domain)"
        case .expired(let at): return "\(code): \(at)"
        case .invalidFreshAuthEvidence(let why): return "\(code): \(why)"
        default: return code
        }
    }
}

/// What the host expects of the presentation. The host sets these itself;
/// they are never read from what the presenter sent.
public struct EntityLinkAdmissionPolicy: Sendable {
    public var presentationChallenge: Data
    public var presentationDomain: String
    /// The credential must carry a passkey confirmation over the request it
    /// was approved for, and `freshAuthVerifier` must accept it.
    public var requireFreshAuthEvidence: Bool
    public var freshAuthVerifier: EntityLinkAdmissionFreshAuthVerifier?

    public init(
        presentationChallenge: Data, presentationDomain: String,
        requireFreshAuthEvidence: Bool = false, freshAuthVerifier: EntityLinkAdmissionFreshAuthVerifier? = nil
    ) {
        self.presentationChallenge = presentationChallenge
        self.presentationDomain = presentationDomain
        self.requireFreshAuthEvidence = requireFreshAuthEvidence
        self.freshAuthVerifier = freshAuthVerifier
    }
}

/// The host's check of the passkey confirmation in a link credential. It gets
/// the evidence, the signed subject it sits in and who issued the credential.
/// What it can check depends on what the host knows about the entity's passkeys.
public typealias EntityLinkAdmissionFreshAuthVerifier = @Sendable (
    IdentityLinkFreshAuthEvidence, SameEntityIdentityLinkCredentialSubject, IdentityPublicKeyDescriptor
) async throws -> Bool

public struct EntityLinkAdmissionResult: Equatable, Sendable {
    public var record: IdentityLinkRecord
    public var credentialID: String
    public var presentationID: String
}

/// What a linked key sends to a host that has not seen it before.
public struct EntityLinkAdmissionEnvelope: Codable {
    public var challengeID: String
    public var credential: VCClaim
    public var presentation: VCPresentation
    public var issuerIdentity: IdentityPublicKeyDescriptor
    /// The entity's current status list, carried by the key itself from the
    /// host where its link is kept. The host verifies it like any other list.
    public var status: EntityLinkStatusEnvelope?

    public init(
        challengeID: String, credential: VCClaim, presentation: VCPresentation,
        issuerIdentity: IdentityPublicKeyDescriptor, status: EntityLinkStatusEnvelope? = nil
    ) {
        self.challengeID = challengeID
        self.credential = credential
        self.presentation = presentation
        self.issuerIdentity = issuerIdentity
        self.status = status
    }
}

public struct EntityLinkAdmissionChallenge: Codable, Equatable, Sendable {
    public var challengeID: String
    public var challenge: Data
    /// The domain the presentation must be bound to: this host, as it names itself.
    public var domain: String
    public var expiresAt: String
}

/// The challenges a host has handed out and not yet seen answered. Each is
/// used once, lives five minutes, and the number waiting is bounded: in all,
/// and for each key that asks. Any key may ask, so one key must not be able
/// to take all of them.
public actor EntityLinkAdmissionChallenges {
    public static let shared = EntityLinkAdmissionChallenges()
    public static let lifetime: TimeInterval = 300
    public static let capacity = 256
    public static let capacityPerRequester = 4

    private var pending: [String: (challenge: Data, domain: String, expiresAt: Date, requester: String?)] = [:]

    public init() {}

    public func issue(domain: String, requester: String? = nil, now: Date = Date()) throws -> EntityLinkAdmissionChallenge {
        pending = pending.filter { $0.value.expiresAt > now }
        guard pending.count < Self.capacity else {
            throw EntityLinkAdmissionError.tooManyPendingChallenges
        }
        if let requester {
            guard pending.values.filter({ $0.requester == requester }).count < Self.capacityPerRequester else {
                throw EntityLinkAdmissionError.tooManyPendingChallenges
            }
        }
        var generator = SystemRandomNumberGenerator()
        let challenge = Data((0..<32).map { _ in UInt8.random(in: 0...255, using: &generator) })
        let challengeID = UUID().uuidString
        let expiresAt = now.addingTimeInterval(Self.lifetime)
        pending[challengeID] = (challenge, domain, expiresAt, requester)
        return EntityLinkAdmissionChallenge(
            challengeID: challengeID, challenge: challenge, domain: domain,
            expiresAt: IdentityLinkProtocolService.iso8601(expiresAt))
    }

    /// Removes the challenge whether or not the proof that follows holds.
    public func consume(_ challengeID: String, now: Date = Date()) -> EntityLinkAdmissionPolicy? {
        guard let entry = pending.removeValue(forKey: challengeID), entry.expiresAt > now else { return nil }
        return EntityLinkAdmissionPolicy(presentationChallenge: entry.challenge, presentationDomain: entry.domain)
    }
}

public enum EntityLinkAdmission {
    public static let admittedLinkIDPrefix = "admitted-"

    /// The link ID an admitted credential gets on every host: one credential, one link.
    public static func linkID(forCredentialID credentialID: String) -> String {
        admittedLinkIDPrefix + credentialID
    }

    /// The credential an admitted link came from; nil for a link made by the ceremony on this host.
    public static func credentialID(forAdmittedLinkID linkID: String) -> String? {
        guard linkID.hasPrefix(admittedLinkIDPrefix) else { return nil }
        return String(linkID.dropFirst(admittedLinkIDPrefix.count))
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
        if policy.requireFreshAuthEvidence {
            guard let evidence = subject.freshAuthEvidence else {
                throw EntityLinkAdmissionError.missingFreshAuthEvidence
            }
            guard evidence.challenge == subject.enrollmentRequestHash else {
                throw EntityLinkAdmissionError.invalidFreshAuthEvidence("challenge does not match request hash")
            }
            guard let verifier = policy.freshAuthVerifier else {
                throw EntityLinkAdmissionError.invalidFreshAuthEvidence("no verifier available")
            }
            guard (try? await verifier(evidence, subject, issuer)) == true else {
                throw EntityLinkAdmissionError.invalidFreshAuthEvidence("verifier rejected evidence")
            }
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
        await registry.admit(owner: try IdentityLinkProtocolService.descriptor(for: owner), record: result.record)
        return result
    }

    /// The whole exchange as an anchor runs it: the challenge this host issued
    /// is spent, then the proof is verified against it. Nothing is registered;
    /// the anchor stores the record and registers it.
    public static func verify(
        envelope: EntityLinkAdmissionEnvelope,
        owner: Identity,
        identityDomain: String,
        challenges: EntityLinkAdmissionChallenges = .shared,
        registry: IdentityLinkRegistry = .shared,
        runtimePolicy: IdentityLinkRuntimePolicy = .shared,
        now: Date = Date()
    ) async throws -> EntityLinkAdmissionResult {
        guard var policy = await challenges.consume(envelope.challengeID, now: now) else {
            throw EntityLinkAdmissionError.unknownOrExpiredChallenge
        }
        // A host that demands a fresh passkey for linking demands it of links made elsewhere too.
        policy.requireFreshAuthEvidence = await runtimePolicy.requireFreshAuthEvidence
        policy.freshAuthVerifier = await runtimePolicy.admissionFreshAuthVerifier
        return try await verify(
            credential: envelope.credential, presentation: envelope.presentation, issuer: envelope.issuerIdentity,
            owner: owner, identityDomain: identityDomain, policy: policy, registry: registry, now: now)
    }
}
