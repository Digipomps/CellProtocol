// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@testable import CellBase

/// purpose://candidate.entitetsutvidelse.linked-key-under-agreement (A1),
/// .scoped-never-inherits (A2) and the anti-purpose «never wider than the entity».
/// An agreement is given to an entity. Every whole key of that entity may use
/// it, each proving its own key. Runs on Linux too.
final class EntityExtensionAgreementTests: XCTestCase {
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

    // test.utvidelse.agreement-linked
    func testWholeLinkedKeyUsesTheAgreementGivenToItsEntity() async throws {
        let bob = await vault.makeIdentity(displayName: "bob-owns-the-cell")
        let alice = await vault.makeIdentity(displayName: "alice-owner-key")
        let phone = await vault.makeIdentity(displayName: "alice-phone")
        let cell = await EntityExtensionTestSupport.cellSharingUnderAgreement(owner: bob)
        defer { Task { await IdentityLinkRegistry.shared.clear(ownerUUID: alice.uuid) } }

        let state = await EntityExtensionTestSupport.grantShared(on: cell, to: alice, by: bob)
        XCTAssertEqual(state, .signed)
        let aliceDecision = await cell.authorizationDecision(requestedAccess: "r---", at: "shared", for: alice)
        XCTAssertEqual(aliceDecision.path, .signedContract, aliceDecision.reason)

        // Before the link the phone is a stranger to Bob's cell.
        let before = await cell.authorizationDecision(requestedAccess: "r---", at: "shared", for: phone)
        XCTAssertFalse(before.allowed)

        let completion = try await EntityExtensionTestSupport.link(phone, into: alice, domains: [cell.identityDomain])

        let decision = await cell.authorizationDecision(requestedAccess: "r---", at: "shared", for: phone)
        print("ENTITY-EXTENSION agreement-linked: allowed=\(decision.allowed) path=\(decision.path.rawValue) code=\(decision.reasonCode ?? "-")")
        XCTAssertTrue(decision.allowed, decision.reason)
        XCTAssertEqual(decision.path, .signedContract)
        XCTAssertEqual(decision.reasonCode, "linked_identity_agreement")
        XCTAssertEqual(decision.agreementRef, aliceDecision.agreementRef)
        XCTAssertEqual(decision.contractRef, aliceDecision.contractRef)
        XCTAssertTrue(decision.reason.contains(completion.record.linkID), decision.reason)
        let value = try await cell.get(keypath: "shared", requester: phone)
        XCTAssertEqual(value, .string("shared under agreement"))

        // Never wider than the entity: what Alice may not read, the phone may not read.
        let aliceOnPrivate = await cell.authorizationDecision(requestedAccess: "r---", at: "private", for: alice)
        let phoneOnPrivate = await cell.authorizationDecision(requestedAccess: "r---", at: "private", for: phone)
        XCTAssertFalse(aliceOnPrivate.allowed)
        XCTAssertFalse(phoneOnPrivate.allowed)
        let aliceWrites = await cell.authorizationDecision(requestedAccess: "-w--", at: "shared", for: alice)
        let phoneWrites = await cell.authorizationDecision(requestedAccess: "-w--", at: "shared", for: phone)
        XCTAssertFalse(aliceWrites.allowed)
        XCTAssertFalse(phoneWrites.allowed)

        // A revoked link carries nothing.
        await IdentityLinkRegistry.shared.revoke(
            ownerUUID: alice.uuid, linkID: completion.record.linkID, revokedAt: IdentityLinkProtocolService.iso8601(Date())
        )
        let revoked = await cell.authorizationDecision(requestedAccess: "r---", at: "shared", for: phone)
        XCTAssertFalse(revoked.allowed)
        let aliceStill = await cell.authorizationDecision(requestedAccess: "r---", at: "shared", for: alice)
        XCTAssertTrue(aliceStill.allowed, "the agreement itself is untouched")
    }

    func testLinkedKeyMustProveItsOwnKey() async throws {
        let bob = await vault.makeIdentity(displayName: "bob-owns-the-cell")
        let alice = await vault.makeIdentity(displayName: "alice-owner-key")
        let phone = await vault.makeIdentity(displayName: "alice-phone")
        let cell = await EntityExtensionTestSupport.cellSharingUnderAgreement(owner: bob)
        defer { Task { await IdentityLinkRegistry.shared.clear(ownerUUID: alice.uuid) } }
        let state = await EntityExtensionTestSupport.grantShared(on: cell, to: alice, by: bob)
        XCTAssertEqual(state, .signed)
        let completion = try await EntityExtensionTestSupport.link(phone, into: alice, domains: [cell.identityDomain])

        // The phone's UUID and public key, without control of the private key.
        let impostor = IdentityLinkProtocolService.identity(from: completion.record.linkedIdentity)
        let decision = await cell.authorizationDecision(requestedAccess: "r---", at: "shared", for: impostor)
        XCTAssertFalse(decision.allowed, decision.reason)
    }

    func testAgreementGivenToOneLinkedKeyIsTheEntitys() async throws {
        // Old agreements too: one signed for the phone is used by the owner key and by the tablet.
        let bob = await vault.makeIdentity(displayName: "bob-owns-the-cell")
        let alice = await vault.makeIdentity(displayName: "alice-owner-key")
        let phone = await vault.makeIdentity(displayName: "alice-phone")
        let tablet = await vault.makeIdentity(displayName: "alice-tablet")
        let stranger = await vault.makeIdentity(displayName: "stranger")
        let cell = await EntityExtensionTestSupport.cellSharingUnderAgreement(owner: bob)
        defer { Task { await IdentityLinkRegistry.shared.clear(ownerUUID: alice.uuid) } }
        try await EntityExtensionTestSupport.link(phone, into: alice, domains: [cell.identityDomain])
        try await EntityExtensionTestSupport.link(tablet, into: alice, domains: [cell.identityDomain])
        let state = await EntityExtensionTestSupport.grantShared(on: cell, to: phone, by: bob)
        XCTAssertEqual(state, .signed)

        for (name, identity) in [("owner key", alice), ("tablet", tablet), ("phone", phone)] {
            let decision = await cell.authorizationDecision(requestedAccess: "r---", at: "shared", for: identity)
            XCTAssertTrue(decision.allowed, "\(name): \(decision.reason)")
        }
        let strangerDecision = await cell.authorizationDecision(requestedAccess: "r---", at: "shared", for: stranger)
        XCTAssertFalse(strangerDecision.allowed)
    }

    // test.utvidelse.agreement-scoped-negative, without the scoped-link type: any link that is not whole.
    func testALinkThatIsNotWholeInheritsNoAgreement() async throws {
        let bob = await vault.makeIdentity(displayName: "bob-owns-the-cell")
        let alice = await vault.makeIdentity(displayName: "alice-owner-key")
        let agent = await vault.makeIdentity(displayName: "alice-agent")
        let cell = await EntityExtensionTestSupport.cellSharingUnderAgreement(owner: bob)
        defer { Task { await IdentityLinkRegistry.shared.clear(ownerUUID: alice.uuid) } }
        let state = await EntityExtensionTestSupport.grantShared(on: cell, to: alice, by: bob)
        XCTAssertEqual(state, .signed)

        try await EntityExtensionTestSupport.link(agent, into: alice, domains: [cell.identityDomain], scopes: ["read_profile"])
        let narrow = await cell.authorizationDecision(requestedAccess: "r---", at: "shared", for: agent)
        XCTAssertFalse(narrow.allowed, "a link without same_entity inherits nothing")

        await IdentityLinkRegistry.shared.clear(ownerUUID: alice.uuid)
        try await EntityExtensionTestSupport.link(agent, into: alice, domains: ["another-domain"])
        let otherDomain = await cell.authorizationDecision(requestedAccess: "r---", at: "shared", for: agent)
        XCTAssertFalse(otherDomain.allowed, "the cell's domain must be in the link")
    }

    func testLinkedKeyIsAMemberWhereItsEntityIs() async throws {
        let bob = await vault.makeIdentity(displayName: "bob-owns-the-cell")
        let alice = await vault.makeIdentity(displayName: "alice-owner-key")
        let phone = await vault.makeIdentity(displayName: "alice-phone")
        let cell = await EntityExtensionTestSupport.cellSharingUnderAgreement(owner: bob)
        defer { Task { await IdentityLinkRegistry.shared.clear(ownerUUID: alice.uuid) } }
        let state = await EntityExtensionTestSupport.grantShared(on: cell, to: alice, by: bob)
        XCTAssertEqual(state, .signed)

        let before = await cell.determineIdentityState(identity: phone)
        XCTAssertEqual(before, .other)
        try await EntityExtensionTestSupport.link(phone, into: alice, domains: [cell.identityDomain])
        let after = await cell.determineIdentityState(identity: phone)
        XCTAssertEqual(after, .member)
        let aliceState = await cell.determineIdentityState(identity: alice)
        XCTAssertEqual(aliceState, .member)
    }

    func testTheOwnerKeyCountsOnlyWhenTheAnchorHasBoundIt() async throws {
        // A link registered for an owner UUID says nothing about which key is the owner's.
        let bob = await vault.makeIdentity(displayName: "bob-owns-the-cell")
        let alice = await vault.makeIdentity(displayName: "alice-owner-key")
        let phone = await vault.makeIdentity(displayName: "alice-phone")
        let cell = await EntityExtensionTestSupport.cellSharingUnderAgreement(owner: bob)
        defer { Task { await IdentityLinkRegistry.shared.clear(ownerUUID: alice.uuid) } }
        let state = await EntityExtensionTestSupport.grantShared(on: cell, to: alice, by: bob)
        XCTAssertEqual(state, .signed)

        let envelope = try await EntityExtensionTestSupport.completionEnvelope(
            issuer: alice, holder: phone, domains: [cell.identityDomain], scopes: [IdentityLinkScope.sameEntity])
        let completion = try await IdentityLinkProtocolService.verifyCompletion(envelope)
        await IdentityLinkRegistry.shared.register(ownerUUID: alice.uuid, completion: completion)
        let unbound = await cell.authorizationDecision(requestedAccess: "r---", at: "shared", for: phone)
        XCTAssertFalse(unbound.allowed, "without a bound owner key the agreement stays with the key it was given to")

        // Another identity under Alice's UUID is not Alice.
        let mallory = await vault.makeIdentity(displayName: "mallory")
        var forged = try IdentityLinkProtocolService.descriptor(for: mallory)
        forged.uuid = alice.uuid
        await IdentityLinkRegistry.shared.bindOwnerKey(ownerUUID: alice.uuid, descriptor: forged)
        let wrongKey = await cell.authorizationDecision(requestedAccess: "r---", at: "shared", for: phone)
        XCTAssertFalse(wrongKey.allowed, "the bound owner key must be the key the agreement was given to")

        await IdentityLinkRegistry.shared.bindOwnerKey(
            ownerUUID: alice.uuid, descriptor: try IdentityLinkProtocolService.descriptor(for: alice))
        let bound = await cell.authorizationDecision(requestedAccess: "r---", at: "shared", for: phone)
        XCTAssertTrue(bound.allowed, bound.reason)
    }

    func testAnOrganizationsAgreementsAreNotInheritedThisWay() async throws {
        let bob = await vault.makeIdentity(displayName: "bob-owns-the-cell")
        let organization = await vault.makeIdentity(displayName: "organization")
        let server = await vault.makeIdentity(displayName: "organization-server")
        let cell = await EntityExtensionTestSupport.cellSharingUnderAgreement(owner: bob)
        defer { Task { await IdentityLinkRegistry.shared.clear(ownerUUID: organization.uuid) } }
        let state = await EntityExtensionTestSupport.grantShared(on: cell, to: organization, by: bob)
        XCTAssertEqual(state, .signed)
        try await EntityExtensionTestSupport.link(server, into: organization, domains: [cell.identityDomain])
        await IdentityLinkRegistry.shared.markOrganization(ownerUUID: organization.uuid, machineIdentityUUIDs: [server.uuid])

        let decision = await cell.authorizationDecision(requestedAccess: "r---", at: "shared", for: server)
        XCTAssertFalse(decision.allowed, "organizations act through approvals and mandates, not through this rule")
    }
}
