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

    // HD-0455. Cold lookup of the requester's own named identity-unique Cell: the peer
    // asks for an origin proof before it answers the first description.
    private let ownRequest = BridgeIdentityProofScope(domain: "expected-domain", resource: "NamedGuestShell")
    private func named(_ identity: Identity, domain: String = "expected-domain", resource: String = "NamedGuestShell") -> IdentitySigningChallenge {
        var value = challenge(identity); value.domain = domain; value.resource = resource; return value
    }

    func testBeforeDescriptionOnlyTheTrustedOwnNamedRequestIsProven() async throws {
        let vault = MockIdentityVault()
        let owner = await vault.identity(for: "local", makeNewIfNotFound: true)!
        let authorization = BridgeIdentityProofAuthorization(owner: owner, ownNamedRequest: ownRequest)
        authorization.begin(operation(owner, .description, 1), now: now)
        XCTAssertNotNil(authorization.permit(for: named(owner), identity: owner, now: now))
        // The peer chooses neither domain nor resource: none of these is signed.
        XCTAssertNil(authorization.permit(for: named(owner, domain: "other-domain"), identity: owner, now: now), "wrong domain")
        XCTAssertNil(authorization.permit(for: named(owner, resource: "OtherNamedCell"), identity: owner, now: now), "other name")
        XCTAssertNil(authorization.permit(for: challenge(owner), identity: owner, now: now), "concrete Cell in the trusted domain")
        XCTAssertNil(authorization.permit(for: named(owner, domain: "other-domain", resource: "expected-cell"), identity: owner, now: now), "concrete Cell elsewhere")

        // No trusted own request: nothing is signed before a description.
        let plain = BridgeIdentityProofAuthorization(owner: owner)
        plain.begin(operation(owner, .description, 1), now: now)
        XCTAssertNil(plain.permit(for: named(owner), identity: owner, now: now))
        XCTAssertNil(plain.permit(for: challenge(owner), identity: owner, now: now))
        // An incomplete trusted scope is no scope.
        for broken in [BridgeIdentityProofScope(domain: "", resource: "NamedGuestShell"),
                       BridgeIdentityProofScope(domain: "expected-domain", resource: "")] {
            let authorization = BridgeIdentityProofAuthorization(owner: owner, ownNamedRequest: broken)
            authorization.begin(operation(owner, .description, 1), now: now)
            XCTAssertNil(authorization.permit(for: named(owner, domain: broken.domain, resource: broken.resource), identity: owner, now: now))
        }
        // Only the first description, and only description.
        for kind in [Command.get, .set, .feed, .admit] {
            let other = BridgeIdentityProofAuthorization(owner: owner, ownNamedRequest: ownRequest)
            other.begin(operation(owner, kind, 1), now: now)
            XCTAssertNil(other.permit(for: named(owner), identity: owner, now: now), kind.rawValue)
        }
        let once = BridgeIdentityProofAuthorization(owner: owner, ownNamedRequest: ownRequest)
        once.begin(operation(owner, .description, 1), now: now)
        once.complete(1)
        once.begin(operation(owner, .description, 2), now: now)
        XCTAssertNil(once.permit(for: named(owner), identity: owner, now: now))
        let expired = BridgeIdentityProofAuthorization(owner: owner, ownNamedRequest: ownRequest)
        expired.begin(operation(owner, .description, 1), now: now)
        XCTAssertNil(expired.permit(for: named(owner), identity: owner, now: now.addingTimeInterval(5)))
        // A host pin is never widened by the named request, and [] denies everything.
        for pins in [[BridgeIdentityProofScope](), [BridgeIdentityProofScope(domain: "expected-domain", resource: "pinned-cell")]] {
            let pinned = BridgeIdentityProofAuthorization(owner: owner, scopes: pins, ownNamedRequest: ownRequest)
            pinned.begin(operation(owner, .description, 1), now: now)
            XCTAssertNil(pinned.permit(for: named(owner), identity: owner, now: now))
            XCTAssertNil(pinned.permit(for: challenge(owner), identity: owner, now: now))
        }
        // A remote descriptor or another identity cannot use the request.
        let relayed = BridgeIdentityProofAuthorization(owner: owner, ownNamedRequest: ownRequest)
        relayed.begin(operation(owner.publicIdentitySnapshot(), .description, 1), now: now)
        XCTAssertNil(relayed.permit(for: named(owner), identity: owner, now: now))
        let stranger = await vault.identity(for: "other-local", makeNewIfNotFound: true)!
        authorization.begin(operation(owner, .description, 3), now: now)
        XCTAssertNil(authorization.permit(for: named(stranger), identity: stranger, now: now))
    }

    func testConcreteCellIsProvenOnlyAfterADescriptionInTheTrustedDomainOwnedByTheRequester() async throws {
        let vault = MockIdentityVault()
        let owner = await vault.identity(for: "local", makeNewIfNotFound: true)!
        let stranger = await vault.identity(for: "other-local", makeNewIfNotFound: true)!
        let authorization = BridgeIdentityProofAuthorization(owner: owner, ownNamedRequest: ownRequest)
        authorization.begin(operation(owner, .description, 1), now: now)
        XCTAssertNotNil(authorization.permit(for: named(owner), identity: owner, now: now))
        authorization.discovered(domain: scope.domain, resource: scope.resource, owner: owner.publicIdentitySnapshot())
        authorization.complete(1)
        authorization.begin(operation(owner, .set, 2), now: now)
        XCTAssertNotNil(authorization.permit(for: challenge(owner), identity: owner, now: now))
        // The peer resolves the named Cell again inside later operations.
        XCTAssertNotNil(authorization.permit(for: named(owner), identity: owner, now: now))
        var sibling = challenge(owner); sibling.resource = "sibling-cell-in-same-domain"
        XCTAssertNil(authorization.permit(for: sibling, identity: owner, now: now))
        XCTAssertNil(authorization.permit(for: named(owner, domain: "other-domain"), identity: owner, now: now))

        // Wrong domain, another owner or no owner in the description: no concrete proof, ever.
        let refusals: [(String, String, Identity?)] = [
            ("other-domain", scope.resource, owner.publicIdentitySnapshot()),
            (scope.domain, scope.resource, stranger.publicIdentitySnapshot()),
            (scope.domain, scope.resource, nil)
        ]
        for (domain, resource, describedOwner) in refusals {
            let refused = BridgeIdentityProofAuthorization(owner: owner, ownNamedRequest: ownRequest)
            refused.begin(operation(owner, .description, 1), now: now)
            let permit = try XCTUnwrap(refused.permit(for: named(owner), identity: owner, now: now))
            refused.discovered(domain: domain, resource: resource, owner: describedOwner)
            XCTAssertFalse(refused.isCurrent(permit, now: now))
            for kind in [Command.description, .get, .set] {
                refused.begin(operation(owner, kind, 2), now: now)
                XCTAssertNil(refused.permit(for: named(owner, domain: domain, resource: resource), identity: owner, now: now))
                XCTAssertNil(refused.permit(for: named(owner), identity: owner, now: now))
            }
            // A later honest description on the same generation does not reopen it.
            refused.discovered(domain: scope.domain, resource: scope.resource, owner: owner.publicIdentitySnapshot())
            refused.begin(operation(owner, .set, 3), now: now)
            XCTAssertNil(refused.permit(for: challenge(owner), identity: owner, now: now))
            // A new transport generation starts clean.
            refused.reset()
            refused.begin(operation(owner, .description, 4), now: now)
            XCTAssertNotNil(refused.permit(for: named(owner), identity: owner, now: now))
        }
        // Host policy can expect a generic Cell type's own domain for the concrete Cell.
        let generic = BridgeIdentityProofAuthorization(owner: owner, ownNamedRequest: ownRequest, describedDomain: "generic-domain")
        generic.begin(operation(owner, .description, 1), now: now)
        XCTAssertNotNil(generic.permit(for: named(owner), identity: owner, now: now))
        XCTAssertNil(generic.permit(for: named(owner, domain: "generic-domain"), identity: owner, now: now))
        generic.discovered(domain: "generic-domain", resource: scope.resource, owner: owner.publicIdentitySnapshot())
        generic.begin(operation(owner, .get, 2), now: now)
        XCTAssertNotNil(generic.permit(for: named(owner, domain: "generic-domain", resource: scope.resource), identity: owner, now: now))
        XCTAssertNil(generic.permit(for: challenge(owner), identity: owner, now: now), "the scaffold domain is not the concrete domain here")
        let strict = BridgeIdentityProofAuthorization(owner: owner, ownNamedRequest: ownRequest, describedDomain: "generic-domain")
        strict.begin(operation(owner, .description, 1), now: now)
        strict.discovered(domain: scope.domain, resource: scope.resource, owner: owner.publicIdentitySnapshot())
        strict.begin(operation(owner, .get, 2), now: now)
        XCTAssertNil(strict.permit(for: challenge(owner), identity: owner, now: now))
        // Without a trusted own request, ordinary discovery is unchanged.
        let plain = BridgeIdentityProofAuthorization(owner: owner)
        plain.discovered(domain: scope.domain, resource: scope.resource, owner: stranger.publicIdentitySnapshot())
        plain.begin(operation(owner, .get, 1), now: now)
        XCTAssertNotNil(plain.permit(for: challenge(owner), identity: owner, now: now))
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
