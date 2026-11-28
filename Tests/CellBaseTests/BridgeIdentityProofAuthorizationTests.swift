// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@testable import CellBase

final class BridgeIdentityProofAuthorizationTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000)
    private let scope = BridgeIdentityProofScope(domain: "expected-domain", resource: "expected-cell")

    func testActiveOperationRejectsWrongPrincipalDomainResourceActionAndAudience() async throws {
        let vault = MockIdentityVault()
        let owner = await vault.identity(for: "local", makeNewIfNotFound: true)!
        let other = await vault.identity(for: "other-local", makeNewIfNotFound: true)!
        let authorization = BridgeIdentityProofAuthorization(owner: owner, scopes: [scope])
        authorization.begin(command(owner), now: now)
        let expected = challenge(owner)
        XCTAssertNotNil(authorization.permit(for: expected, identity: owner, now: now))
        XCTAssertNil(authorization.permit(for: challenge(other), identity: other, now: now))
        for field in [\IdentitySigningChallenge.domain, \.resource, \.action, \.audience] {
            var wrong = expected
            wrong[keyPath: field] = "different"
            XCTAssertNil(authorization.permit(for: wrong, identity: owner, now: now))
        }
    }

    func testProofAuthorityEndsOnResponseTimeoutOrTransportReset() async throws {
        let vault = MockIdentityVault()
        let owner = await vault.identity(for: "local", makeNewIfNotFound: true)!
        let authorization = BridgeIdentityProofAuthorization(owner: owner, scopes: [scope])
        authorization.begin(command(owner), now: now)
        let proof = challenge(owner)
        let permit = try XCTUnwrap(authorization.permit(for: proof, identity: owner, now: now))
        authorization.complete(1)
        XCTAssertNil(authorization.permit(for: proof, identity: owner, now: now))
        XCTAssertFalse(authorization.isCurrent(permit, now: now))
        authorization.begin(command(owner), now: now)
        XCTAssertNil(authorization.permit(for: proof, identity: owner, now: now.addingTimeInterval(5)))
        authorization.begin(command(owner), now: now)
        authorization.reset()
        XCTAssertNil(authorization.permit(for: proof, identity: owner, now: now))
        XCTAssertFalse(authorization.isCurrent(permit, now: now))
    }

    func testRemoteDescriptorCannotCreateLocalProofAuthority() async throws {
        let vault = MockIdentityVault()
        let owner = await vault.identity(for: "local", makeNewIfNotFound: true)!
        let authorization = BridgeIdentityProofAuthorization(owner: owner, scopes: [scope])
        let remote = owner.publicIdentitySnapshot()
        authorization.begin(command(remote), now: now)
        XCTAssertNil(authorization.permit(for: challenge(owner), identity: owner, now: now))
        remote.identityVault = BridgeIdentityVault(cloudBridge: nil)
        authorization.begin(command(remote), now: now)
        XCTAssertNil(authorization.permit(for: challenge(owner), identity: owner, now: now))
    }

    func testDiscoveryCannotOverridePinnedScopeOrAuthorizeWithoutLocalOperation() async throws {
        let vault = MockIdentityVault()
        let owner = await vault.identity(for: "local", makeNewIfNotFound: true)!
        let authorization = BridgeIdentityProofAuthorization(owner: owner, scopes: [scope])
        authorization.discovered(domain: "hostile", resource: "other-cell")
        XCTAssertNil(authorization.permit(for: challenge(owner), identity: owner, now: now))
        authorization.begin(command(owner), now: now)
        XCTAssertNotNil(authorization.permit(for: challenge(owner), identity: owner, now: now))
        var wrong = challenge(owner)
        wrong.domain = "hostile"
        wrong.resource = "other-cell"
        XCTAssertNil(authorization.permit(for: wrong, identity: owner, now: now))
    }

    func testFeedPermitSurvivesSetCompletionAcrossCommandIDs() async throws {
        let vault = MockIdentityVault()
        let owner = await vault.identity(for: "local", makeNewIfNotFound: true)!
        for iteration in 0..<256 {
            let authority = BridgeIdentityProofAuthorization(owner: owner, scopes: [scope])
            let feedID = iteration * 2 + 2
            let setID = feedID + 1
            authority.begin(operation(owner, .feed, feedID), now: now, monotonic: 100)
            authority.begin(operation(owner, .set, setID), now: now, monotonic: 100)
            let permit = try XCTUnwrap(authority.permit(for: challenge(owner), identity: owner, now: now, monotonic: 100))
            XCTAssertEqual(permit.commandID, feedID)
            authority.complete(setID)
            XCTAssertTrue(authority.isCurrent(permit, now: now, monotonic: 100))
            authority.complete(feedID)
            XCTAssertFalse(authority.isCurrent(permit, now: now, monotonic: 100))
        }
    }

    func testSetPermitSelectsLatestDeadline() async throws {
        let vault = MockIdentityVault()
        let owner = await vault.identity(for: "local", makeNewIfNotFound: true)!
        let authority = BridgeIdentityProofAuthorization(owner: owner, scopes: [scope])
        for id in 1...32 {
            authority.begin(operation(owner, .set, id), now: now.addingTimeInterval(Double(id) / 100), monotonic: 100 + Double(id) / 100)
        }
        let permit = try XCTUnwrap(authority.permit(for: challenge(owner), identity: owner, now: now.addingTimeInterval(1), monotonic: 101))
        XCTAssertEqual(permit.commandID, 32)
        authority.complete(1)
        XCTAssertTrue(authority.isCurrent(permit, now: now.addingTimeInterval(1), monotonic: 101))
    }

    func testCompletedAndExpiredLeasesAreNeverSelected() async throws {
        let vault = MockIdentityVault()
        let owner = await vault.identity(for: "local", makeNewIfNotFound: true)!
        let authority = BridgeIdentityProofAuthorization(owner: owner, scopes: [scope])
        authority.begin(operation(owner, .feed, 1), now: now, monotonic: 100)
        authority.complete(1)
        authority.begin(operation(owner, .set, 2), now: now, monotonic: 100)
        authority.begin(operation(owner, .set, 3), now: now.addingTimeInterval(1), monotonic: 101)
        let permit = try XCTUnwrap(authority.permit(for: challenge(owner), identity: owner, now: now.addingTimeInterval(5), monotonic: 105))
        XCTAssertEqual(permit.commandID, 3)
        XCTAssertNil(authority.permit(for: challenge(owner), identity: owner, now: now.addingTimeInterval(6), monotonic: 106))
        XCTAssertFalse(authority.isCurrent(permit, now: now.addingTimeInterval(6), monotonic: 106))
    }

    func testEqualDeadlinesAndFeedsChooseLowestCommandIDAndResetInvalidates() async throws {
        let vault = MockIdentityVault()
        let owner = await vault.identity(for: "local", makeNewIfNotFound: true)!
        for kind in [Command.set, .feed] {
            let authority = BridgeIdentityProofAuthorization(owner: owner, scopes: [scope])
            for id in (1...32).reversed() {
                authority.begin(operation(owner, kind, id), now: now, monotonic: 100)
            }
            let permit = try XCTUnwrap(authority.permit(for: challenge(owner), identity: owner, now: now, monotonic: 100))
            XCTAssertEqual(permit.commandID, 1)
            authority.reset()
            authority.begin(operation(owner, kind, 1), now: now, monotonic: 100)
            XCTAssertFalse(authority.isCurrent(permit, now: now, monotonic: 100))
            XCTAssertNotNil(authority.permit(for: challenge(owner), identity: owner, now: now, monotonic: 100))
        }
    }

    // HD-0455: cold lookup of an identity-unique Cell. The peer asks for an origin
    // proof before it answers the first description, so nothing is discovered yet.
    func testFirstDescriptionBootstrapsExactlyOneScopeThatTheDescriptionMustName() async throws {
        let vault = MockIdentityVault()
        let owner = await vault.identity(for: "local", makeNewIfNotFound: true)!
        let authorization = BridgeIdentityProofAuthorization(owner: owner)
        authorization.begin(operation(owner, .description, 1), now: now)
        let permit = try XCTUnwrap(authorization.permit(for: challenge(owner), identity: owner, now: now))
        XCTAssertTrue(authorization.isCurrent(permit, now: now))
        // The lease is now bound: a second scope on the same description is refused.
        var other = challenge(owner); other.resource = "another-cell"
        XCTAssertNil(authorization.permit(for: other, identity: owner, now: now))
        XCTAssertNotNil(authorization.permit(for: challenge(owner), identity: owner, now: now))
        authorization.discovered(domain: scope.domain, resource: scope.resource)
        authorization.complete(1)
        // Afterwards the bridge behaves as with ordinary discovery.
        authorization.begin(operation(owner, .set, 2), now: now)
        XCTAssertNotNil(authorization.permit(for: challenge(owner), identity: owner, now: now))
        XCTAssertNil(authorization.permit(for: other, identity: owner, now: now))
    }

    func testBootstrapIsOnlyForTheFirstDescriptionAndNeverWithPinnedScopes() async throws {
        let vault = MockIdentityVault()
        let owner = await vault.identity(for: "local", makeNewIfNotFound: true)!
        // Any other command without a discovered scope gets no authority.
        for kind in [Command.get, .set, .feed, .admit] {
            let authorization = BridgeIdentityProofAuthorization(owner: owner)
            authorization.begin(operation(owner, kind, 1), now: now)
            XCTAssertNil(authorization.permit(for: challenge(owner), identity: owner, now: now), kind.rawValue)
        }
        // An empty host pin denies every scope, also during description.
        let pinnedEmpty = BridgeIdentityProofAuthorization(owner: owner, scopes: [])
        pinnedEmpty.begin(operation(owner, .description, 1), now: now)
        XCTAssertNil(pinnedEmpty.permit(for: challenge(owner), identity: owner, now: now))
        // A host pin for another scope is not widened by a challenge.
        let pinnedOther = BridgeIdentityProofAuthorization(owner: owner,
            scopes: [BridgeIdentityProofScope(domain: scope.domain, resource: "pinned-cell")])
        pinnedOther.begin(operation(owner, .description, 1), now: now)
        XCTAssertNil(pinnedOther.permit(for: challenge(owner), identity: owner, now: now))
        // Only once per bridge generation, and not after the lease has expired.
        let once = BridgeIdentityProofAuthorization(owner: owner)
        once.begin(operation(owner, .description, 1), now: now)
        once.complete(1)
        once.begin(operation(owner, .description, 2), now: now)
        XCTAssertNil(once.permit(for: challenge(owner), identity: owner, now: now))
        let expired = BridgeIdentityProofAuthorization(owner: owner)
        expired.begin(operation(owner, .description, 1), now: now)
        XCTAssertNil(expired.permit(for: challenge(owner), identity: owner, now: now.addingTimeInterval(5)))
        // A remote descriptor or a foreign identity cannot open the bootstrap.
        let remote = owner.publicIdentitySnapshot()
        let relayed = BridgeIdentityProofAuthorization(owner: owner)
        relayed.begin(operation(remote, .description, 1), now: now)
        XCTAssertNil(relayed.permit(for: challenge(owner), identity: owner, now: now))
    }

    func testDescriptionNamingAnotherScopeThanTheProofClosesTheBridgeForProofs() async throws {
        let vault = MockIdentityVault()
        let owner = await vault.identity(for: "local", makeNewIfNotFound: true)!
        let authorization = BridgeIdentityProofAuthorization(owner: owner)
        authorization.begin(operation(owner, .description, 1), now: now)
        let permit = try XCTUnwrap(authorization.permit(for: challenge(owner), identity: owner, now: now))
        authorization.discovered(domain: scope.domain, resource: "a-different-cell")
        XCTAssertFalse(authorization.isCurrent(permit, now: now))
        var different = challenge(owner); different.resource = "a-different-cell"
        for kind in [Command.description, .get, .set] {
            authorization.begin(operation(owner, kind, 2), now: now)
            XCTAssertNil(authorization.permit(for: challenge(owner), identity: owner, now: now))
            XCTAssertNil(authorization.permit(for: different, identity: owner, now: now))
        }
        // A later honest description on the same generation does not reopen it.
        authorization.discovered(domain: scope.domain, resource: scope.resource)
        authorization.begin(operation(owner, .set, 3), now: now)
        XCTAssertNil(authorization.permit(for: challenge(owner), identity: owner, now: now))
        // A new transport generation starts clean.
        authorization.reset()
        authorization.begin(operation(owner, .description, 4), now: now)
        XCTAssertNotNil(authorization.permit(for: challenge(owner), identity: owner, now: now))
    }

    // First visit: the peer proves the requester for the named Cell before it
    // creates the requester's instance, so the challenge names the Cell the
    // bridge asked for and the description names the new concrete Cell.
    func testFirstDescriptionAnswersForItsOwnNamedRequestAndTheDescribedDomainMustMatch() async throws {
        let vault = MockIdentityVault()
        let owner = await vault.identity(for: "local", makeNewIfNotFound: true)!
        func named(_ domain: String = "expected-domain") -> IdentitySigningChallenge {
            var value = challenge(owner); value.domain = domain; value.resource = "NamedGuestShell"; return value
        }
        let authorization = BridgeIdentityProofAuthorization(owner: owner, bootstrapResource: "/NamedGuestShell ".trimmingCharacters(in: CharacterSet(charactersIn: "/")))
        authorization.begin(operation(owner, .description, 1), now: now)
        XCTAssertNotNil(authorization.permit(for: named(), identity: owner, now: now))
        // The same name under another domain, and a concrete Cell in another domain, are refused.
        XCTAssertNil(authorization.permit(for: named("other-domain"), identity: owner, now: now))
        var foreign = challenge(owner); foreign.domain = "other-domain"
        XCTAssertNil(authorization.permit(for: foreign, identity: owner, now: now))
        // One concrete Cell in the same domain may follow (owner check of the created instance).
        XCTAssertNotNil(authorization.permit(for: challenge(owner), identity: owner, now: now))
        var second = challenge(owner); second.resource = "second-cell"
        XCTAssertNil(authorization.permit(for: second, identity: owner, now: now))
        authorization.discovered(domain: scope.domain, resource: scope.resource)
        authorization.complete(1)
        authorization.begin(operation(owner, .get, 2), now: now)
        XCTAssertNotNil(authorization.permit(for: challenge(owner), identity: owner, now: now))
        // The peer resolves the named Cell again inside later operations: the bridge
        // keeps answering for its own name, in the described domain only.
        XCTAssertNotNil(authorization.permit(for: named(), identity: owner, now: now))
        XCTAssertNil(authorization.permit(for: named("other-domain"), identity: owner, now: now))
        var sibling = challenge(owner); sibling.resource = "sibling-cell-in-same-domain"
        XCTAssertNil(authorization.permit(for: sibling, identity: owner, now: now))
        // A host pin is never widened by the named request.
        let pinned = BridgeIdentityProofAuthorization(owner: owner, scopes: [scope], bootstrapResource: "NamedGuestShell")
        pinned.discovered(domain: scope.domain, resource: scope.resource)
        pinned.begin(operation(owner, .get, 1), now: now)
        XCTAssertNil(pinned.permit(for: named(), identity: owner, now: now))

        // A description in another domain than the named proof closes the bridge for proofs.
        let hostile = BridgeIdentityProofAuthorization(owner: owner, bootstrapResource: "NamedGuestShell")
        hostile.begin(operation(owner, .description, 1), now: now)
        XCTAssertNotNil(hostile.permit(for: named(), identity: owner, now: now))
        hostile.discovered(domain: "other-domain", resource: "any-cell")
        hostile.begin(operation(owner, .get, 2), now: now)
        var described = challenge(owner); described.domain = "other-domain"; described.resource = "any-cell"
        XCTAssertNil(hostile.permit(for: described, identity: owner, now: now))

        // Without the caller's own named request, a name is only an ordinary first scope.
        let unnamed = BridgeIdentityProofAuthorization(owner: owner)
        unnamed.begin(operation(owner, .description, 1), now: now)
        XCTAssertNotNil(unnamed.permit(for: named(), identity: owner, now: now))
        XCTAssertNil(unnamed.permit(for: challenge(owner), identity: owner, now: now))
        // Another command than description never uses the named request.
        let later = BridgeIdentityProofAuthorization(owner: owner, bootstrapResource: "NamedGuestShell")
        later.begin(operation(owner, .set, 1), now: now)
        XCTAssertNil(later.permit(for: named(), identity: owner, now: now))
    }

    private func operation(_ identity: Identity, _ kind: Command, _ id: Int) -> BridgeCommand {
        BridgeCommand(cmd: kind.rawValue, identity: identity, payload: nil, cid: id)
    }

    private func command(_ identity: Identity) -> BridgeCommand {
        BridgeCommand(cmd: Command.get.rawValue, identity: identity, payload: .string("value"), cid: 1)
    }

    private func challenge(_ identity: Identity) -> IdentitySigningChallenge {
        IdentitySigningChallenge(identityUUID: identity.uuid,
                                 publicKeyFingerprint: identity.signingPublicKeyFingerprint,
                                 domain: scope.domain, resource: scope.resource,
                                 action: "checkIdentityOrigin", audience: "GeneralCell",
                                 nonce: Data(repeating: 1, count: 32), issuedAt: now)
    }
}
