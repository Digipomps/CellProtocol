// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@testable import CellBase

/// purpose://candidate.entitetsutvidelse.status-list (B3).
/// test.utvidelse.revoke-propagates and test.utvidelse.stale-status-denied.
/// The first host is where the link was made and where it is revoked. The
/// second host is the process-wide registry that cells consult. Time is the
/// registry's own clock, moved by the test.
final class EntityLinkStatusListTests: XCTestCase {
    private typealias Support = EntityExtensionTestSupport
    private var previousVault: IdentityVaultProtocol?
    private let vault = OrganizerAccessTestIdentityVault()
    /// Whole seconds: the lists carry their time as ISO 8601 without fractions.
    private let t0 = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))

    override func setUp() {
        super.setUp()
        previousVault = CellBase.defaultIdentityVault
        CellBase.defaultIdentityVault = vault
    }

    override func tearDown() async throws {
        await IdentityLinkRegistry.shared.setClock { Date() }
        CellBase.defaultIdentityVault = previousVault
    }

    private func clock(_ registry: IdentityLinkRegistry = .shared, at offset: TimeInterval) async {
        let now = t0.addingTimeInterval(offset)
        await registry.setClock { now }
    }

    private func secret(owner: Identity) async -> GeneralCell {
        let cell = await GeneralCell(owner: owner)
        await cell.addInterceptForGet(requester: owner, key: "secret") { _, _ in .string("owner only") }
        return cell
    }

    private func admit(_ link: Support.PortableLink, by holder: Identity, owner: Identity, domain: String,
                       registry: IdentityLinkRegistry = .shared) async throws {
        let challenge = Support.challenge()
        try await EntityLinkAdmission.admit(
            credential: link.credential, presentation: try await Support.presentation(of: link, by: holder, challenge: challenge),
            issuer: link.issuer, owner: owner, identityDomain: domain,
            policy: EntityLinkAdmissionPolicy(presentationChallenge: challenge, presentationDomain: Support.secondHostDomain),
            registry: registry)
    }

    /// The first host as far as status goes: its signing key and the owner's word that it is the one.
    private struct FirstHost {
        var authority: Identity
        var designation: EntityLinkStatusAuthority

        func says(_ valid: [String], owner: Identity, at now: Date) async throws -> EntityLinkStatusEnvelope {
            EntityLinkStatusEnvelope(
                designation: designation,
                list: try await EntityLinkStatus.issue(ownerUUID: owner.uuid, validCredentialIDs: valid, authority: authority, now: now))
        }
    }

    private func firstHost(of owner: Identity, designatedAt offset: TimeInterval = -3600) async throws -> FirstHost {
        let authority = await vault.makeIdentity(displayName: "first-host-status-key")
        return FirstHost(authority: authority, designation: try await EntityLinkStatus.designate(
            authority: try IdentityLinkProtocolService.descriptor(for: authority), owner: owner, now: t0.addingTimeInterval(offset)))
    }

    private func decide(_ cell: GeneralCell, _ identity: Identity, _ keypath: String = "secret") async -> String {
        let decision = await cell.authorizationDecision(requestedAccess: "r---", at: keypath, for: identity)
        return "allowed=\(decision.allowed) code=\(decision.reasonCode ?? "-")"
    }

    private func refusal(_ attempt: () async throws -> Void) async -> String {
        do { try await attempt() } catch let error as EntityLinkStatusError { return error.code } catch { return "unexpected \(error)" }
        return "accepted"
    }

    // test.utvidelse.revoke-propagates
    func testARevokedLinkStopsWorkingOnTheNextHostWithinTenMinutes() async throws {
        let alice = await vault.makeIdentity(displayName: "alice-owner-key")
        let phone = await vault.makeIdentity(displayName: "alice-phone")
        let cell = await secret(owner: alice)
        defer { Task { await IdentityLinkRegistry.shared.clear(ownerUUID: alice.uuid) } }
        let firstRegistry = IdentityLinkRegistry()
        let link = try await Support.linkOnFirstHost(phone, into: alice, domains: [cell.identityDomain], firstHost: firstRegistry)
        let host1 = try await firstHost(of: alice)
        let shared = IdentityLinkRegistry.shared
        await shared.bindOwnerKey(ownerUUID: alice.uuid, descriptor: try IdentityLinkProtocolService.descriptor(for: alice))
        await clock(at: 0)
        try await admit(link, by: phone, owner: alice, domain: cell.identityDomain)

        // Admitted, but the second host has heard nothing from the entity's home yet.
        let unheard = await decide(cell, phone)
        print("ENTITY-EXTENSION revoke-propagates t+0s no list: \(unheard)")
        XCTAssertEqual(unheard, "allowed=false code=linked_identity_status_list_stale")

        try await shared.acceptStatus(ownerUUID: alice.uuid, envelope: try await host1.says([link.credential.id], owner: alice, at: t0))
        let listed = await decide(cell, phone)
        print("ENTITY-EXTENSION revoke-propagates t+0s fresh list: \(listed)")
        XCTAssertEqual(listed, "allowed=true code=linked_identity_proof")

        // t+60 s: the link is revoked at home. The second host cannot know yet.
        await firstRegistry.revoke(ownerUUID: alice.uuid, linkID: link.completion.record.linkID,
                                   revokedAt: IdentityLinkProtocolService.iso8601(t0.addingTimeInterval(60)))
        await clock(at: 60)
        let justRevoked = await decide(cell, phone)
        print("ENTITY-EXTENSION revoke-propagates t+60s revoked at home, old list: \(justRevoked)")
        XCTAssertEqual(justRevoked, "allowed=true code=linked_identity_proof")
        await clock(at: 600)
        let lastSecond = await decide(cell, phone)
        XCTAssertEqual(lastSecond, "allowed=true code=linked_identity_proof", "the list is ten minutes old to the second")

        // Without any new list the link stops when the old list turns ten minutes: nine minutes after the revocation.
        await clock(at: 601)
        let stale = await decide(cell, phone)
        print("ENTITY-EXTENSION revoke-propagates t+601s no new list: \(stale)")
        XCTAssertEqual(stale, "allowed=false code=linked_identity_status_list_stale")

        // With a new list it stops at once, and says so.
        try await shared.acceptStatus(ownerUUID: alice.uuid, envelope: try await host1.says([], owner: alice, at: t0.addingTimeInterval(601)))
        let revoked = await decide(cell, phone)
        print("ENTITY-EXTENSION revoke-propagates t+601s new list: \(revoked)")
        XCTAssertEqual(revoked, "allowed=false code=linked_identity_not_on_status_list")
    }

    // test.utvidelse.stale-status-denied
    func testWithoutAFreshListTheNextHostRefusesAndTheHomeHostDoesNot() async throws {
        let alice = await vault.makeIdentity(displayName: "alice-owner-key")
        let phone = await vault.makeIdentity(displayName: "alice-phone")
        let tablet = await vault.makeIdentity(displayName: "alice-tablet")
        let bob = await vault.makeIdentity(displayName: "bob")
        let cell = await secret(owner: alice)
        let bobsCell = await Support.cellSharingUnderAgreement(owner: bob)
        defer { Task { await IdentityLinkRegistry.shared.clear(ownerUUID: alice.uuid) } }
        let shared = IdentityLinkRegistry.shared
        await shared.bindOwnerKey(ownerUUID: alice.uuid, descriptor: try IdentityLinkProtocolService.descriptor(for: alice))
        await clock(at: 0)

        // The tablet was linked by the ceremony on this host: this host is its home.
        try await Support.link(tablet, into: alice, domains: [cell.identityDomain, bobsCell.identityDomain])
        // The phone was linked elsewhere and admitted here.
        let link = try await Support.linkOnFirstHost(
            phone, into: alice, domains: [cell.identityDomain, bobsCell.identityDomain], firstHost: IdentityLinkRegistry())
        try await admit(link, by: phone, owner: alice, domain: cell.identityDomain)
        let host1 = try await firstHost(of: alice)
        try await shared.acceptStatus(ownerUUID: alice.uuid, envelope: try await host1.says([link.credential.id], owner: alice, at: t0))
        let state = await Support.grantShared(on: bobsCell, to: alice, by: bob)
        XCTAssertEqual(state, .signed)

        let fresh = await [decide(cell, phone), decide(bobsCell, phone, "shared"), decide(cell, tablet), decide(bobsCell, tablet, "shared")]
        XCTAssertEqual(fresh, [
            "allowed=true code=linked_identity_proof", "allowed=true code=linked_identity_agreement",
            "allowed=true code=linked_identity_proof", "allowed=true code=linked_identity_agreement"])

        // Eleven minutes on, the home has not been reached.
        await clock(at: 660)
        let phoneOwn = await decide(cell, phone)
        let phoneAgreement = await decide(bobsCell, phone, "shared")
        print("ENTITY-EXTENSION stale-status-denied admitted key, list 11 min old: own=\(phoneOwn) agreement=\(phoneAgreement)")
        XCTAssertEqual(phoneOwn, "allowed=false code=linked_identity_status_list_stale")
        XCTAssertEqual(phoneAgreement, "allowed=false code=linked_identity_status_list_stale")
        let tabletOwn = await decide(cell, tablet)
        let tabletAgreement = await decide(bobsCell, tablet, "shared")
        print("ENTITY-EXTENSION stale-status-denied key linked on this host, same moment: own=\(tabletOwn) agreement=\(tabletAgreement)")
        XCTAssertEqual(tabletOwn, "allowed=true code=linked_identity_proof")
        XCTAssertEqual(tabletAgreement, "allowed=true code=linked_identity_agreement")
        let owner = await decide(cell, alice)
        XCTAssertTrue(owner.hasPrefix("allowed=true"))

        // A fresh list brings the phone back without anything else being done.
        try await shared.acceptStatus(
            ownerUUID: alice.uuid, envelope: try await host1.says([link.credential.id], owner: alice, at: t0.addingTimeInterval(660)))
        let back = await decide(cell, phone)
        XCTAssertEqual(back, "allowed=true code=linked_identity_proof")
    }

    /// The reason the list names what is valid: a revoked key signs a link for
    /// one more key, which the home host never sees.
    func testALinkTheHomeHostNeverSawIsNeverUsableOnTheNextHost() async throws {
        let alice = await vault.makeIdentity(displayName: "alice-owner-key")
        let phone = await vault.makeIdentity(displayName: "alice-phone")
        let hidden = await vault.makeIdentity(displayName: "made-by-the-revoked-phone")
        let cell = await secret(owner: alice)
        defer { Task { await IdentityLinkRegistry.shared.clear(ownerUUID: alice.uuid) } }
        let shared = IdentityLinkRegistry.shared
        await shared.bindOwnerKey(ownerUUID: alice.uuid, descriptor: try IdentityLinkProtocolService.descriptor(for: alice))
        await clock(at: 0)
        let link = try await Support.linkOnFirstHost(phone, into: alice, domains: [cell.identityDomain], firstHost: IdentityLinkRegistry())
        try await admit(link, by: phone, owner: alice, domain: cell.identityDomain)
        let host1 = try await firstHost(of: alice)
        try await shared.acceptStatus(ownerUUID: alice.uuid, envelope: try await host1.says([link.credential.id], owner: alice, at: t0))

        // The phone is revoked at home at t+60 s. On this host it is still a whole key for a few minutes more,
        // and uses them to link a key of its own making.
        await clock(at: 60)
        let own = try await Support.linkOnFirstHost(
            hidden, into: alice, issuedBy: phone, domains: [cell.identityDomain], firstHost: IdentityLinkRegistry())
        try await admit(own, by: hidden, owner: alice, domain: cell.identityDomain)
        let now = await decide(cell, hidden)
        print("ENTITY-EXTENSION status-list link the home never saw: \(now)")
        XCTAssertEqual(now, "allowed=false code=linked_identity_not_on_status_list")

        // The phone cannot vouch for it either: only the owner key names who signs lists.
        let phoneAsAuthority = EntityLinkStatusEnvelope(
            designation: try await EntityLinkStatus.designate(
                authority: try IdentityLinkProtocolService.descriptor(for: phone), owner: phone, now: t0.addingTimeInterval(60)),
            list: try await EntityLinkStatus.issue(
                ownerUUID: alice.uuid, validCredentialIDs: [link.credential.id, own.credential.id], authority: phone, now: t0.addingTimeInterval(60)))
        let selfVouched = await refusal { try await shared.acceptStatus(ownerUUID: alice.uuid, envelope: phoneAsAuthority) }
        XCTAssertEqual(selfVouched, "link_status_wrong_entity")
        var forged = phoneAsAuthority
        forged.designation.ownerUUID = alice.uuid
        let forgedResult = await refusal { try await shared.acceptStatus(ownerUUID: alice.uuid, envelope: forged) }
        XCTAssertEqual(forgedResult, "link_status_authority_not_designated_by_owner")

        // Ten minutes after the last list from home, both are out.
        await clock(at: 601)
        let later = await [decide(cell, phone), decide(cell, hidden)]
        XCTAssertEqual(later, Array(repeating: "allowed=false code=linked_identity_status_list_stale", count: 2))
    }

    func testEveryOtherListIsRefusedWithItsOwnCode() async throws {
        let alice = await vault.makeIdentity(displayName: "alice-owner-key")
        let carol = await vault.makeIdentity(displayName: "carol-owner-key")
        let host = IdentityLinkRegistry()
        await clock(host, at: 0)
        let host1 = try await firstHost(of: alice)
        let good = try await host1.says(["credential-1"], owner: alice, at: t0)

        // A host that does not know the entity's owner key takes no list for it.
        let unknown = await refusal { try await host.acceptStatus(ownerUUID: alice.uuid, envelope: good) }
        XCTAssertEqual(unknown, "link_status_owner_key_unknown")
        await host.bindOwnerKey(ownerUUID: alice.uuid, descriptor: try IdentityLinkProtocolService.descriptor(for: alice))
        await host.bindOwnerKey(ownerUUID: carol.uuid, descriptor: try IdentityLinkProtocolService.descriptor(for: carol))

        // Carol's list, handed in as Alice's.
        let carols = try await firstHost(of: carol).says(["credential-1"], owner: carol, at: t0)
        let wrongEntity = await refusal { try await host.acceptStatus(ownerUUID: alice.uuid, envelope: carols) }
        XCTAssertEqual(wrongEntity, "link_status_wrong_entity")

        // Signed by somebody else than the key the owner pointed out.
        let other = await vault.makeIdentity(displayName: "another-host")
        var otherSigner = good
        otherSigner.list = try await EntityLinkStatus.issue(ownerUUID: alice.uuid, validCredentialIDs: ["credential-1"], authority: other, now: t0)
        let notAuthority = await refusal { try await host.acceptStatus(ownerUUID: alice.uuid, envelope: otherSigner) }
        XCTAssertEqual(notAuthority, "link_status_list_not_signed_by_authority")

        // One more credential written in after signing.
        var padded = good
        padded.list.validCredentialIDs = ["credential-1", "credential-2"]
        let tampered = await refusal { try await host.acceptStatus(ownerUUID: alice.uuid, envelope: padded) }
        XCTAssertEqual(tampered, "link_status_list_not_signed_by_authority")

        // Dated ahead of this host's clock, and too old on arrival.
        let ahead = try await host1.says(["credential-1"], owner: alice, at: t0.addingTimeInterval(120))
        let future = await refusal { try await host.acceptStatus(ownerUUID: alice.uuid, envelope: ahead) }
        XCTAssertEqual(future, "link_status_list_from_the_future")
        let old = try await host1.says(["credential-1"], owner: alice, at: t0.addingTimeInterval(-601))
        let tooOld = await refusal { try await host.acceptStatus(ownerUUID: alice.uuid, envelope: old) }
        XCTAssertEqual(tooOld, "link_status_list_too_old")

        // The good one is taken, and survives the wire.
        let received = try JSONDecoder().decode(EntityLinkStatusEnvelope.self, from: JSONEncoder().encode(good))
        XCTAssertEqual(received, good)
        let accepted = await refusal { try await host.acceptStatus(ownerUUID: alice.uuid, envelope: received) }
        XCTAssertEqual(accepted, "accepted")

        // A newer list without the credential, then the older one again: no going back.
        await clock(host, at: 30)
        let newer = try await host1.says([], owner: alice, at: t0.addingTimeInterval(30))
        let newerResult = await refusal { try await host.acceptStatus(ownerUUID: alice.uuid, envelope: newer) }
        XCTAssertEqual(newerResult, "accepted")
        let rollback = await refusal { try await host.acceptStatus(ownerUUID: alice.uuid, envelope: good) }
        XCTAssertEqual(rollback, "link_status_list_older_than_held")

        // Nor back to an authority the owner pointed out earlier.
        let earlier = try await firstHost(of: alice, designatedAt: -7200).says(["credential-1"], owner: alice, at: t0.addingTimeInterval(30))
        let oldAuthority = await refusal { try await host.acceptStatus(ownerUUID: alice.uuid, envelope: earlier) }
        XCTAssertEqual(oldAuthority, "link_status_authority_older_than_held")
        // A later designation by the owner replaces the one held.
        let moved = try await firstHost(of: alice, designatedAt: -60).says(["credential-1"], owner: alice, at: t0.addingTimeInterval(30))
        let movedResult = await refusal { try await host.acceptStatus(ownerUUID: alice.uuid, envelope: moved) }
        XCTAssertEqual(movedResult, "accepted")
    }
}
