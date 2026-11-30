// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@testable import CellBase

/// The signed enrollment ceremony, as a holder and an issuer run it, for the
/// entity-extension tests. Nothing here bypasses verification.
enum EntityExtensionTestSupport {
    static let audience = "staging.haven.digipomps.org"

    /// Builds the passkey confirmation from the request hash, as the issuing device does.
    typealias Evidence = @Sendable (Data) -> IdentityLinkFreshAuthEvidence?

    static let passkeyOverRequest: Evidence = { requestHash in
        IdentityLinkFreshAuthEvidence(
            method: "webauthn", challenge: requestHash, performedAt: IdentityLinkProtocolService.iso8601(Date()),
            credentialID: Data("passkey-1".utf8), authenticatorData: Data([1]), clientDataJSON: Data("{}".utf8), signature: Data([2]))
    }

    /// `evidence` goes into the signed approval and from there into the
    /// credential. `credentialEvidence` puts something else in the credential.
    static func completionEnvelope(
        issuer: Identity, holder: Identity, domains: [String], scopes: [String],
        now: Date = Date(), validFor: TimeInterval = 600, audience: String = EntityExtensionTestSupport.audience, origin: String? = nil,
        evidence: Evidence? = nil, credentialEvidence: Evidence? = nil
    ) async throws -> IdentityLinkCompletionEnvelope {
        let descriptor = try IdentityLinkProtocolService.descriptor(for: holder)
        var request = IdentityEnrollmentRequest(
            requestID: "request-\(UUID().uuidString)",
            entityBinding: EntityBindingDescriptor(
                mode: .localEntityAnchor, entityAnchorReference: "cell:///EntityAnchor", audience: audience
            ),
            newIdentity: descriptor,
            requestedDomains: domains,
            requestedIdentityContexts: ["binding"],
            requestedScopes: scopes,
            audience: audience,
            origin: origin ?? "https://\(audience)",
            createdAt: IdentityLinkProtocolService.iso8601(now),
            expiresAt: IdentityLinkProtocolService.iso8601(now.addingTimeInterval(600)),
            nonce: Data((0..<32).map(UInt8.init)),
            platform: "ios",
            deviceLabel: "HAVEN-appen"
        )
        let payload = try request.canonicalPayloadData()
        let maybeSignature = try await holder.sign(data: payload)
        let signature = try XCTUnwrap(maybeSignature)
        request.proof = IdentityEnrollmentRequestProof(
            byIdentityUUID: holder.uuid, algorithm: descriptor.algorithm, curveType: descriptor.curveType, signature: signature
        )
        let requestHash = try IdentityLinkProtocolService.requestHash(for: request)
        let approval = try await IdentityLinkProtocolService.approveEnrollmentRequest(
            request, issuerIdentity: issuer, createdAt: now, expiresAt: now.addingTimeInterval(300), jti: "jti-\(UUID().uuidString)",
            freshAuthEvidence: evidence?(requestHash)
        )
        var credentialApproval = approval
        if let credentialEvidence { credentialApproval.freshAuthEvidence = credentialEvidence(requestHash) }
        let credential = try await IdentityLinkProtocolService.issueSameEntityCredential(
            request: request, approval: credentialApproval, issuerIdentity: issuer, validUntil: now.addingTimeInterval(validFor), revocationReference: nil
        )
        let challenge = Data("verifier-challenge-32-bytes-2026".utf8)
        let presentation = try await IdentityLinkProtocolService.makeVerifierBoundPresentation(
            credential: credential, holderIdentity: holder, challenge: challenge, domain: audience
        )
        return IdentityLinkCompletionEnvelope(
            request: request, approval: approval, sameEntityCredential: credential, presentation: presentation,
            issuerIdentity: try IdentityLinkProtocolService.descriptor(for: issuer),
            expectedAudience: request.audience, expectedOrigin: request.origin,
            expectedPresentationChallenge: challenge, expectedPresentationDomain: audience
        )
    }

    /// Runs the ceremony and registers the link with the host registry, as an anchor does.
    @discardableResult
    static func link(
        _ holder: Identity, into owner: Identity, domains: [String], scopes: [String] = [IdentityLinkScope.sameEntity],
        registry: IdentityLinkRegistry = .shared
    ) async throws -> IdentityLinkCompletionResult {
        let envelope = try await completionEnvelope(issuer: owner, holder: holder, domains: domains, scopes: scopes)
        let completion = try await IdentityLinkProtocolService.verifyCompletion(envelope)
        await registry.bindOwnerKey(ownerUUID: owner.uuid, descriptor: try IdentityLinkProtocolService.descriptor(for: owner))
        await registry.register(ownerUUID: owner.uuid, completion: completion)
        return completion
    }

    /// A cell owned by `owner` that offers `shared` for reading under an agreement.
    static func cellSharingUnderAgreement(owner: Identity) async -> GeneralCell {
        let cell = await GeneralCell(owner: owner)
        cell.agreementTemplate.conditions = []
        cell.agreementTemplate.grants = [Grant(keypath: "shared", permission: "r---")]
        await cell.addInterceptForGet(requester: owner, key: "shared") { _, _ in .string("shared under agreement") }
        await cell.addInterceptForGet(requester: owner, key: "private") { _, _ in .string("owner only") }
        return cell
    }

    static func grantShared(on cell: GeneralCell, to subject: Identity, by owner: Identity) async -> AgreementState {
        let agreement = Agreement(owner: owner)
        agreement.conditions = []
        agreement.grants = [Grant(keypath: "shared", permission: "r---")]
        return await cell.addAgreement(agreement, for: subject, authorizedBy: owner)
    }

    /// What a linked key carries from the host where it was linked: the
    /// credential and who issued it.
    struct PortableLink {
        var credential: VCClaim
        var issuer: IdentityPublicKeyDescriptor
        var completion: IdentityLinkCompletionResult
    }

    /// Links `holder` into `owner` on the first host (its own registry) and
    /// returns what the holder takes with it.
    static func linkOnFirstHost(
        _ holder: Identity, into owner: Identity, issuedBy issuer: Identity? = nil, domains: [String],
        scopes: [String] = [IdentityLinkScope.sameEntity], firstHost: IdentityLinkRegistry,
        now: Date = Date(), validFor: TimeInterval = 30 * 24 * 3600, evidence: Evidence? = nil
    ) async throws -> PortableLink {
        let signer = issuer ?? owner
        let envelope = try await completionEnvelope(
            issuer: signer, holder: holder, domains: domains, scopes: scopes, now: now, validFor: validFor, evidence: evidence)
        let completion = try await IdentityLinkProtocolService.verifyCompletion(envelope, now: now)
        await firstHost.bindOwnerKey(ownerUUID: owner.uuid, descriptor: try IdentityLinkProtocolService.descriptor(for: owner))
        await firstHost.register(ownerUUID: owner.uuid, completion: completion)
        return PortableLink(credential: envelope.sameEntityCredential, issuer: envelope.issuerIdentity, completion: completion)
    }

    static let secondHostDomain = "second-host.example"

    /// What the entity's home says right now, as the next host receives it:
    /// `homeKey` is the status key the owner pointed out an hour ago.
    static func homeStatus(
        of owner: Identity, valid: [String], signedBy homeKey: Identity, at now: Date = Date()
    ) async throws -> EntityLinkStatusEnvelope {
        EntityLinkStatusEnvelope(
            designation: try await EntityLinkStatus.designate(
                authority: try IdentityLinkProtocolService.descriptor(for: homeKey), owner: owner,
                now: Date(timeIntervalSince1970: 1_790_000_000)),
            list: try await EntityLinkStatus.issue(ownerUUID: owner.uuid, validCredentialIDs: valid, authority: homeKey, now: now))
    }

    /// The next host takes a fresh list from the entity's home naming `valid`.
    static func nextHostHears(
        of owner: Identity, valid: [String], signedBy homeKey: Identity, registry: IdentityLinkRegistry = .shared
    ) async throws {
        await registry.bindOwnerKey(ownerUUID: owner.uuid, descriptor: try IdentityLinkProtocolService.descriptor(for: owner))
        try await registry.acceptStatus(
            ownerUUID: owner.uuid, envelope: try await homeStatus(of: owner, valid: valid, signedBy: homeKey))
    }

    static func challenge() -> Data { Data((0..<32).map { _ in UInt8.random(in: 0...255) }) }

    static func presentation(
        of link: PortableLink, by holder: Identity, challenge: Data, domain: String = secondHostDomain
    ) async throws -> VCPresentation {
        try await IdentityLinkProtocolService.makeVerifierBoundPresentation(
            credential: link.credential, holderIdentity: holder, challenge: challenge, domain: domain)
    }
}
