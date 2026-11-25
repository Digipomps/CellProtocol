// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@testable import CellBase

/// purpose://candidate.entitetsutvidelse.issued-with-fresh-passkey (B2).
/// test.utvidelse.fresh-passkey: a host that demands a fresh passkey for
/// linking demands it of a link made elsewhere too. The confirmation travels
/// inside the signed credential.
final class EntityLinkFreshPasskeyTests: XCTestCase {
    private typealias Support = EntityExtensionTestSupport
    private var previousVault: IdentityVaultProtocol?
    private let vault = OrganizerAccessTestIdentityVault()

    override func setUp() {
        super.setUp()
        previousVault = CellBase.defaultIdentityVault
        CellBase.defaultIdentityVault = vault
    }

    override func tearDown() {
        CellBase.defaultIdentityVault = previousVault
        super.tearDown()
    }

    private actor Seen {
        var evidence: [IdentityLinkFreshAuthEvidence] = []
        func note(_ value: IdentityLinkFreshAuthEvidence) { evidence.append(value) }
    }

    private struct Host {
        var owner: Identity
        var domain: String
        var registry: IdentityLinkRegistry
    }

    private func secondHost(for owner: Identity) async throws -> Host {
        let cell = await GeneralCell(owner: owner)
        let registry = IdentityLinkRegistry()
        await registry.bindOwnerKey(ownerUUID: owner.uuid, descriptor: try IdentityLinkProtocolService.descriptor(for: owner))
        return Host(owner: owner, domain: cell.identityDomain, registry: registry)
    }

    private func outcome(
        _ link: Support.PortableLink, by holder: Identity, on host: Host,
        requireFreshAuthEvidence: Bool = true, verifier: EntityLinkAdmissionFreshAuthVerifier?
    ) async throws -> String {
        let challenge = Support.challenge()
        do {
            _ = try await EntityLinkAdmission.verify(
                credential: link.credential, presentation: try await Support.presentation(of: link, by: holder, challenge: challenge),
                issuer: link.issuer, owner: host.owner, identityDomain: host.domain,
                policy: EntityLinkAdmissionPolicy(
                    presentationChallenge: challenge, presentationDomain: Support.secondHostDomain,
                    requireFreshAuthEvidence: requireFreshAuthEvidence, freshAuthVerifier: verifier),
                registry: host.registry)
            return "admitted"
        } catch let error as EntityLinkAdmissionError {
            return error.description
        }
    }

    func testACredentialWithPasskeyConfirmationIsAdmittedWhereTheHostDemandsOne() async throws {
        let alice = await vault.makeIdentity(displayName: "alice-owner-key")
        let phone = await vault.makeIdentity(displayName: "alice-phone")
        let host = try await secondHost(for: alice)
        let link = try await Support.linkOnFirstHost(
            phone, into: alice, domains: [host.domain], firstHost: IdentityLinkRegistry(), evidence: Support.passkeyOverRequest)
        let subject: SameEntityIdentityLinkCredentialSubject =
            try IdentityLinkProtocolService.decodeObject(link.credential.credentialSubject)
        XCTAssertEqual(subject.freshAuthEvidence?.challenge, subject.enrollmentRequestHash)

        let seen = Seen()
        let result = try await outcome(link, by: phone, on: host) { evidence, verifiedSubject, issuer in
            await seen.note(evidence)
            return verifiedSubject.enrollmentRequestHash == evidence.challenge && issuer.uuid == alice.uuid
        }
        print("ENTITY-EXTENSION fresh-passkey with evidence: \(result)")
        XCTAssertEqual(result, "admitted")
        let handed = await seen.evidence
        XCTAssertEqual(handed, [subject.freshAuthEvidence].compactMap { $0 }, "the host's verifier gets the evidence from the signed credential")
    }

    func testWithoutConfirmationOrWithOneOverAnotherRequestTheCredentialIsRefused() async throws {
        let alice = await vault.makeIdentity(displayName: "alice-owner-key")
        let phone = await vault.makeIdentity(displayName: "alice-phone")
        let host = try await secondHost(for: alice)
        let accepts: EntityLinkAdmissionFreshAuthVerifier = { _, _, _ in true }

        // No passkey confirmation at all.
        let bare = try await Support.linkOnFirstHost(phone, into: alice, domains: [host.domain], firstHost: IdentityLinkRegistry())
        let missing = try await outcome(bare, by: phone, on: host, verifier: accepts)
        print("ENTITY-EXTENSION fresh-passkey none: \(missing)")
        XCTAssertEqual(missing, "link_credential_fresh_auth_missing")
        // The same credential is fine on a host that does not demand one.
        let lenient = try await outcome(bare, by: phone, on: host, requireFreshAuthEvidence: false, verifier: nil)
        XCTAssertEqual(lenient, "admitted")

        // A confirmation given over something else than this link request.
        let overAnotherRequest: Support.Evidence = { _ in Support.passkeyOverRequest(Data(repeating: 0xAB, count: 32)) }
        let tablet = await vault.makeIdentity(displayName: "alice-tablet")
        let reused = try await Support.linkOnFirstHost(
            tablet, into: alice, domains: [host.domain], firstHost: IdentityLinkRegistry(), evidence: overAnotherRequest)
        let wrongHash = try await outcome(reused, by: tablet, on: host, verifier: accepts)
        print("ENTITY-EXTENSION fresh-passkey wrong hash: \(wrongHash)")
        XCTAssertEqual(wrongHash, "link_credential_fresh_auth_invalid: challenge does not match request hash")

        // Right hash, but the host's own check says no, throws, or is not there.
        let watch = await vault.makeIdentity(displayName: "alice-watch")
        let good = try await Support.linkOnFirstHost(
            watch, into: alice, domains: [host.domain], firstHost: IdentityLinkRegistry(), evidence: Support.passkeyOverRequest)
        let rejected = try await outcome(good, by: watch, on: host) { _, _, _ in false }
        XCTAssertEqual(rejected, "link_credential_fresh_auth_invalid: verifier rejected evidence")
        struct Broken: Error {}
        let threw = try await outcome(good, by: watch, on: host) { _, _, _ in throw Broken() }
        XCTAssertEqual(threw, "link_credential_fresh_auth_invalid: verifier rejected evidence")
        let noVerifier = try await outcome(good, by: watch, on: host, verifier: nil)
        XCTAssertEqual(noVerifier, "link_credential_fresh_auth_invalid: no verifier available")
    }

    func testAConfirmationPutInAfterSigningBreaksTheCredential() async throws {
        let alice = await vault.makeIdentity(displayName: "alice-owner-key")
        let phone = await vault.makeIdentity(displayName: "alice-phone")
        let host = try await secondHost(for: alice)
        var link = try await Support.linkOnFirstHost(phone, into: alice, domains: [host.domain], firstHost: IdentityLinkRegistry())
        var subject: SameEntityIdentityLinkCredentialSubject =
            try IdentityLinkProtocolService.decodeObject(link.credential.credentialSubject)
        subject.freshAuthEvidence = Support.passkeyOverRequest(subject.enrollmentRequestHash)
        link.credential.credentialSubject = try IdentityLinkProtocolService.object(from: subject)
        let result = try await outcome(link, by: phone, on: host) { _, _, _ in true }
        XCTAssertEqual(result, "link_credential_signature_invalid")
    }

    func testTheHostsLinkPolicyAppliesToAdmissionThroughTheChallenge() async throws {
        let alice = await vault.makeIdentity(displayName: "alice-owner-key")
        let phone = await vault.makeIdentity(displayName: "alice-phone")
        let host = try await secondHost(for: alice)
        let bare = try await Support.linkOnFirstHost(phone, into: alice, domains: [host.domain], firstHost: IdentityLinkRegistry())
        let challenges = EntityLinkAdmissionChallenges()
        let hostPolicy = IdentityLinkRuntimePolicy()
        await hostPolicy.install(
            requireFreshAuthEvidence: true, freshAuthVerifier: nil, hostAudience: Support.secondHostDomain,
            admissionFreshAuthVerifier: { _, _, _ in true })

        func show(_ link: Support.PortableLink, by holder: Identity) async throws -> String {
            let challenge = try await challenges.issue(domain: Support.secondHostDomain)
            let envelope = EntityLinkAdmissionEnvelope(
                challengeID: challenge.challengeID, credential: link.credential,
                presentation: try await Support.presentation(of: link, by: holder, challenge: challenge.challenge, domain: challenge.domain),
                issuerIdentity: link.issuer)
            do {
                _ = try await EntityLinkAdmission.verify(
                    envelope: envelope, owner: alice, identityDomain: host.domain,
                    challenges: challenges, registry: host.registry, runtimePolicy: hostPolicy)
                return "admitted"
            } catch let error as EntityLinkAdmissionError {
                return error.code
            }
        }
        let withoutEvidence = try await show(bare, by: phone)
        XCTAssertEqual(withoutEvidence, "link_credential_fresh_auth_missing")
        let tablet = await vault.makeIdentity(displayName: "alice-tablet")
        let confirmed = try await Support.linkOnFirstHost(
            tablet, into: alice, domains: [host.domain], firstHost: IdentityLinkRegistry(), evidence: Support.passkeyOverRequest)
        let withEvidence = try await show(confirmed, by: tablet)
        XCTAssertEqual(withEvidence, "admitted")
    }

    func testTheCeremonyRefusesACredentialCarryingAnotherConfirmationThanTheApproval() async throws {
        let alice = await vault.makeIdentity(displayName: "alice-owner-key")
        let phone = await vault.makeIdentity(displayName: "alice-phone")
        let cell = await GeneralCell(owner: alice)
        let other: Support.Evidence = { hash in
            var evidence = Support.passkeyOverRequest(hash)
            evidence?.credentialID = Data("another-passkey".utf8)
            return evidence
        }
        let envelope = try await Support.completionEnvelope(
            issuer: alice, holder: phone, domains: [cell.identityDomain], scopes: [IdentityLinkScope.sameEntity],
            evidence: Support.passkeyOverRequest, credentialEvidence: other)
        do {
            _ = try await IdentityLinkProtocolService.verifyCompletion(envelope)
            XCTFail("expected the ceremony to refuse")
        } catch let error as IdentityLinkCompletionError {
            XCTAssertEqual(error, .invalidCredentialSubject("fresh auth evidence"))
        }
        // The same confirmation in both is what the ceremony expects.
        let consistent = try await Support.completionEnvelope(
            issuer: alice, holder: phone, domains: [cell.identityDomain], scopes: [IdentityLinkScope.sameEntity],
            evidence: Support.passkeyOverRequest)
        _ = try await IdentityLinkProtocolService.verifyCompletion(consistent)
    }

    func testAPortableCredentialLivesAsLongAsAskedButNeverBeyondThirtyDays() async throws {
        let alice = await vault.makeIdentity(displayName: "alice-owner-key")
        let phone = await vault.makeIdentity(displayName: "alice-phone")
        let cell = await GeneralCell(owner: alice)
        let now = Date()
        let request = try await Support.completionEnvelope(
            issuer: alice, holder: phone, domains: [cell.identityDomain], scopes: [IdentityLinkScope.sameEntity], now: now).request

        func validUntil(_ asked: Date?) async throws -> Date? {
            let package = try await IdentityLinkProtocolService.approveEnrollment(
                IdentityLinkApprovalEnvelope(
                    request: request, credentialValidUntil: asked.map(IdentityLinkProtocolService.iso8601)),
                issuerIdentity: alice, now: now)
            let subject: SameEntityIdentityLinkCredentialSubject =
                try IdentityLinkProtocolService.decodeObject(package.sameEntityCredential.credentialSubject)
            return ISO8601DateFormatter().date(from: subject.validUntil)
        }
        let unasked = try await validUntil(nil)
        XCTAssertEqual(unasked?.timeIntervalSince(now) ?? 0, 300, accuracy: 2, "unchanged: five minutes unless asked")
        let month = try await validUntil(now.addingTimeInterval(30 * 24 * 3600 - 60))
        XCTAssertEqual(month?.timeIntervalSince(now) ?? 0, 30 * 24 * 3600 - 60, accuracy: 2)
        for refused in [now.addingTimeInterval(31 * 24 * 3600), now.addingTimeInterval(-60)] {
            do {
                _ = try await validUntil(refused)
                XCTFail("expected refusal for \(refused)")
            } catch let error as IdentityLinkCompletionError {
                guard case .invalidExpiry = error else { return XCTFail("unexpected \(error)") }
            }
        }
    }
}
