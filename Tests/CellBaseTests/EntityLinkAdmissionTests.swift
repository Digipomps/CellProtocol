// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@testable import CellBase

/// purpose://candidate.entitetsutvidelse.credential-admits (B1).
/// test.utvidelse.portable-admit and test.utvidelse.portable-negative.
/// The first host has its own registry. The second host is the process-wide
/// one that cells consult; it has never seen the link ceremony. Runs on Linux too.
final class EntityLinkAdmissionTests: XCTestCase {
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

    private func secret(owner: Identity) async -> GeneralCell {
        let cell = await GeneralCell(owner: owner)
        await cell.addInterceptForGet(requester: owner, key: "secret") { _, _ in .string("owner only") }
        return cell
    }

    // test.utvidelse.portable-admit
    func testALinkMadeOnOneHostAdmitsTheKeyOnTheNext() async throws {
        let alice = await vault.makeIdentity(displayName: "alice-owner-key")
        let phone = await vault.makeIdentity(displayName: "alice-phone")
        let cell = await secret(owner: alice)
        defer { Task { await IdentityLinkRegistry.shared.clear(ownerUUID: alice.uuid) } }
        let firstHost = IdentityLinkRegistry()
        let link = try await Support.linkOnFirstHost(phone, into: alice, domains: [cell.identityDomain], firstHost: firstHost)

        // The second host knows the entity, not the phone.
        let before = await cell.authorizationDecision(requestedAccess: "r---", at: "secret", for: phone)
        print("ENTITY-EXTENSION portable-admit before: allowed=\(before.allowed) path=\(before.path.rawValue)")
        XCTAssertFalse(before.allowed)

        let challenge = Support.challenge()
        let presentation = try await Support.presentation(of: link, by: phone, challenge: challenge)
        let admitted = try await EntityLinkAdmission.admit(
            credential: link.credential, presentation: presentation, issuer: link.issuer,
            owner: alice, identityDomain: cell.identityDomain,
            policy: EntityLinkAdmissionPolicy(presentationChallenge: challenge, presentationDomain: Support.secondHostDomain))
        XCTAssertEqual(admitted.record.linkID, EntityLinkAdmission.linkID(forCredentialID: link.credential.id))
        XCTAssertEqual(admitted.record.linkedIdentity.uuid, phone.uuid)
        XCTAssertNotNil(admitted.record.validUntil)

        // Admitted is not yet usable: the host also needs the entity's word that the link still stands.
        let unheard = await cell.authorizationDecision(requestedAccess: "r---", at: "secret", for: phone)
        XCTAssertFalse(unheard.allowed)
        XCTAssertEqual(unheard.reasonCode, "linked_identity_status_list_stale")
        let homeKey = await vault.makeIdentity(displayName: "first-host-status-key")
        try await Support.nextHostHears(of: alice, valid: [link.credential.id], signedBy: homeKey)

        let after = await cell.authorizationDecision(requestedAccess: "r---", at: "secret", for: phone)
        print("ENTITY-EXTENSION portable-admit after: allowed=\(after.allowed) code=\(after.reasonCode ?? "-")")
        XCTAssertTrue(after.allowed, after.reason)
        XCTAssertEqual(after.reasonCode, "linked_identity_proof")
        let value = try await cell.get(keypath: "secret", requester: phone)
        XCTAssertEqual(value, .string("owner only"))

        // Admission is for this owner only.
        let bob = await vault.makeIdentity(displayName: "bob")
        let bobsCell = await secret(owner: bob)
        let elsewhere = await bobsCell.authorizationDecision(requestedAccess: "r---", at: "secret", for: phone)
        XCTAssertFalse(elsewhere.allowed)
    }

    func testAKeyAdmittedHereCanIssueTheNextLinkHere() async throws {
        let alice = await vault.makeIdentity(displayName: "alice-owner-key")
        let phone = await vault.makeIdentity(displayName: "alice-phone")
        let tablet = await vault.makeIdentity(displayName: "alice-tablet")
        let cell = await secret(owner: alice)
        defer { Task { await IdentityLinkRegistry.shared.clear(ownerUUID: alice.uuid) } }
        let firstHost = IdentityLinkRegistry()
        let phoneLink = try await Support.linkOnFirstHost(phone, into: alice, domains: [cell.identityDomain], firstHost: firstHost)
        let tabletLink = try await Support.linkOnFirstHost(
            tablet, into: alice, issuedBy: phone, domains: [cell.identityDomain], firstHost: firstHost)

        // The tablet's credential is signed by the phone, which this host does not know yet.
        let early = Support.challenge()
        await assertRefused(.issuerIsNotTheEntity(phone.uuid)) {
            try await EntityLinkAdmission.admit(
                credential: tabletLink.credential, presentation: try await Support.presentation(of: tabletLink, by: tablet, challenge: early),
                issuer: tabletLink.issuer, owner: alice, identityDomain: cell.identityDomain,
                policy: EntityLinkAdmissionPolicy(presentationChallenge: early, presentationDomain: Support.secondHostDomain))
        }
        // The entity's home stands by both links.
        let homeKey = await vault.makeIdentity(displayName: "first-host-status-key")
        try await Support.nextHostHears(of: alice, valid: [phoneLink.credential.id, tabletLink.credential.id], signedBy: homeKey)
        for (link, holder) in [(phoneLink, phone), (tabletLink, tablet)] {
            let challenge = Support.challenge()
            try await EntityLinkAdmission.admit(
                credential: link.credential, presentation: try await Support.presentation(of: link, by: holder, challenge: challenge),
                issuer: link.issuer, owner: alice, identityDomain: cell.identityDomain,
                policy: EntityLinkAdmissionPolicy(presentationChallenge: challenge, presentationDomain: Support.secondHostDomain))
        }
        let decision = await cell.authorizationDecision(requestedAccess: "r---", at: "secret", for: tablet)
        XCTAssertTrue(decision.allowed, decision.reason)
    }

    // test.utvidelse.portable-negative
    func testEveryOtherProofIsRefusedWithItsOwnCode() async throws {
        let alice = await vault.makeIdentity(displayName: "alice-owner-key")
        let phone = await vault.makeIdentity(displayName: "alice-phone")
        let mallory = await vault.makeIdentity(displayName: "mallory")
        let cell = await secret(owner: alice)
        defer { Task { await IdentityLinkRegistry.shared.clear(ownerUUID: alice.uuid) } }
        let domain = cell.identityDomain
        let firstHost = IdentityLinkRegistry()
        let link = try await Support.linkOnFirstHost(phone, into: alice, domains: [domain], firstHost: firstHost)
        let challenge = Support.challenge()
        let policy = EntityLinkAdmissionPolicy(presentationChallenge: challenge, presentationDomain: Support.secondHostDomain)
        let good = try await Support.presentation(of: link, by: phone, challenge: challenge)

        func admit(_ link: Support.PortableLink, _ presentation: VCPresentation, issuer: IdentityPublicKeyDescriptor? = nil,
                   policy: EntityLinkAdmissionPolicy = policy, now: Date = Date()) async throws {
            try await EntityLinkAdmission.admit(
                credential: link.credential, presentation: presentation, issuer: issuer ?? link.issuer,
                owner: alice, identityDomain: domain, policy: policy, now: now)
        }

        // Issued by a stranger: Mallory links her own second key "into Alice".
        let malloryKey = await vault.makeIdentity(displayName: "mallory-second-key")
        let forged = try await Support.linkOnFirstHost(
            malloryKey, into: alice, issuedBy: mallory, domains: [domain], firstHost: IdentityLinkRegistry())
        let forgedPresentation = try await Support.presentation(of: forged, by: malloryKey, challenge: challenge)
        await assertRefused(.issuerIsNotTheEntity(mallory.uuid)) { try await admit(forged, forgedPresentation) }
        // The same credential, claimed to be issued by Alice.
        await assertRefused(.issuerMismatch) { try await admit(forged, forgedPresentation, issuer: link.issuer) }

        // A copied credential without the phone's private key.
        let copied = try await Support.presentation(of: link, by: mallory, challenge: challenge)
        await assertRefused(.holderMismatch) { try await admit(link, copied) }

        // A presentation made for another host, or over another challenge.
        let otherHost = try await Support.presentation(of: link, by: phone, challenge: challenge, domain: "another-host.example")
        await assertRefused(.invalidPresentation) { try await admit(link, otherHost) }
        let replayed = try await Support.presentation(of: link, by: phone, challenge: Support.challenge())
        await assertRefused(.invalidPresentation) { try await admit(link, replayed) }

        // Expired.
        let later = Date().addingTimeInterval(31 * 24 * 3600)
        do {
            try await admit(link, good, now: later)
            XCTFail("an expired credential must be refused")
        } catch let error as EntityLinkAdmissionError {
            XCTAssertEqual(error.code, "link_credential_expired")
        }

        // Not whole, and not for this domain.
        let agent = await vault.makeIdentity(displayName: "alice-agent")
        let narrow = try await Support.linkOnFirstHost(agent, into: alice, domains: [domain], scopes: ["read_profile"], firstHost: firstHost)
        let narrowPresentation = try await Support.presentation(of: narrow, by: agent, challenge: challenge)
        await assertRefused(.linkIsNotWhole) { try await admit(narrow, narrowPresentation) }
        let elsewhere = try await Support.linkOnFirstHost(agent, into: alice, domains: ["another-domain"], firstHost: firstHost)
        let elsewherePresentation = try await Support.presentation(of: elsewhere, by: agent, challenge: challenge)
        await assertRefused(.domainNotApproved(domain)) { try await admit(elsewhere, elsewherePresentation) }

        // A changed credential no longer carries the issuer's signature.
        var tampered = link
        var subject: SameEntityIdentityLinkCredentialSubject = try IdentityLinkProtocolService.decodeObject(link.credential.credentialSubject)
        subject.approvedDomains.append("every-domain")
        tampered.credential.credentialSubject = try IdentityLinkProtocolService.object(from: subject)
        await assertRefused(.invalidCredentialSignature) { try await admit(tampered, good) }

        // Nothing above left a link behind.
        let links = await IdentityLinkRegistry.shared.activeLinks(ownerUUID: alice.uuid)
        XCTAssertTrue(links.isEmpty, "\(links.map(\.linkID))")
        for stranger in [mallory, malloryKey, agent, phone] {
            let decision = await cell.authorizationDecision(requestedAccess: "r---", at: "secret", for: stranger)
            XCTAssertFalse(decision.allowed)
        }
    }

    func testAnAdmittedLinkEndsWhenTheCredentialDoes() async throws {
        let alice = await vault.makeIdentity(displayName: "alice-owner-key")
        let phone = await vault.makeIdentity(displayName: "alice-phone")
        defer { Task { await IdentityLinkRegistry.shared.clear(ownerUUID: alice.uuid) } }
        let link = try await Support.linkOnFirstHost(
            phone, into: alice, domains: ["private"], firstHost: IdentityLinkRegistry(), validFor: 300)
        let challenge = Support.challenge()
        let admitted = try await EntityLinkAdmission.admit(
            credential: link.credential, presentation: try await Support.presentation(of: link, by: phone, challenge: challenge),
            issuer: link.issuer, owner: alice, identityDomain: "private",
            policy: EntityLinkAdmissionPolicy(presentationChallenge: challenge, presentationDomain: Support.secondHostDomain))
        let key = admitted.record.linkedIdentity.publicKey
        let homeKey = await vault.makeIdentity(displayName: "first-host-status-key")
        try await Support.nextHostHears(of: alice, valid: [link.credential.id], signedBy: homeKey)

        let now = await IdentityLinkRegistry.shared.sameEntityLink(
            ownerUUID: alice.uuid, requesterUUID: phone.uuid, requesterSigningKey: key, domain: "private")
        XCTAssertNotNil(now)
        let afterExpiry = await IdentityLinkRegistry.shared.sameEntityLink(
            ownerUUID: alice.uuid, requesterUUID: phone.uuid, requesterSigningKey: key, domain: "private",
            // The status list is still fresh then; it is the credential that has run out.
            now: Date().addingTimeInterval(400))
        XCTAssertNil(afterExpiry)
    }

    func testAdmissionNeverUndoesARevocation() async throws {
        let alice = await vault.makeIdentity(displayName: "alice-owner-key")
        let phone = await vault.makeIdentity(displayName: "alice-phone")
        let cell = await secret(owner: alice)
        defer { Task { await IdentityLinkRegistry.shared.clear(ownerUUID: alice.uuid) } }
        let link = try await Support.linkOnFirstHost(phone, into: alice, domains: [cell.identityDomain], firstHost: IdentityLinkRegistry())
        func admit() async throws -> EntityLinkAdmissionResult {
            let challenge = Support.challenge()
            return try await EntityLinkAdmission.admit(
                credential: link.credential, presentation: try await Support.presentation(of: link, by: phone, challenge: challenge),
                issuer: link.issuer, owner: alice, identityDomain: cell.identityDomain,
                policy: EntityLinkAdmissionPolicy(presentationChallenge: challenge, presentationDomain: Support.secondHostDomain))
        }
        let admitted = try await admit()
        await IdentityLinkRegistry.shared.revoke(
            ownerUUID: alice.uuid, linkID: admitted.record.linkID, revokedAt: IdentityLinkProtocolService.iso8601(Date()))
        _ = try await admit()
        let decision = await cell.authorizationDecision(requestedAccess: "r---", at: "secret", for: phone)
        XCTAssertFalse(decision.allowed, "showing the credential again does not bring a revoked link back")
    }

    private func assertRefused(
        _ expected: EntityLinkAdmissionError, file: StaticString = #filePath, line: UInt = #line,
        _ attempt: () async throws -> Void
    ) async {
        do {
            try await attempt()
            XCTFail("expected \(expected.code)", file: file, line: line)
        } catch let error as EntityLinkAdmissionError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            XCTFail("unexpected error \(error)", file: file, line: line)
        }
    }
}
