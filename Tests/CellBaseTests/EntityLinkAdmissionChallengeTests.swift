// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@testable import CellBase

/// purpose://candidate.entitetsutvidelse.credential-admits (B1).
/// The challenge a host hands out before it looks at a link credential:
/// chosen by the host, used once, short-lived, bounded in number.
final class EntityLinkAdmissionChallengeTests: XCTestCase {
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

    private func envelope(
        _ link: Support.PortableLink, by holder: Identity, answering challenge: EntityLinkAdmissionChallenge
    ) async throws -> EntityLinkAdmissionEnvelope {
        EntityLinkAdmissionEnvelope(
            challengeID: challenge.challengeID, credential: link.credential,
            presentation: try await Support.presentation(of: link, by: holder, challenge: challenge.challenge, domain: challenge.domain),
            issuerIdentity: link.issuer)
    }

    private func refusal(_ attempt: () async throws -> Void) async -> EntityLinkAdmissionError? {
        do { try await attempt() } catch let error as EntityLinkAdmissionError { return error } catch { XCTFail("unexpected \(error)") }
        return nil
    }

    func testTheHostsChallengeAdmitsOnceAndOnlyOnce() async throws {
        let alice = await vault.makeIdentity(displayName: "alice-owner-key")
        let phone = await vault.makeIdentity(displayName: "alice-phone")
        let cell = await GeneralCell(owner: alice)
        let secondHost = IdentityLinkRegistry()
        await secondHost.bindOwnerKey(ownerUUID: alice.uuid, descriptor: try IdentityLinkProtocolService.descriptor(for: alice))
        let link = try await Support.linkOnFirstHost(phone, into: alice, domains: [cell.identityDomain], firstHost: IdentityLinkRegistry())
        let challenges = EntityLinkAdmissionChallenges()

        let challenge = try await challenges.issue(domain: Support.secondHostDomain)
        XCTAssertEqual(challenge.challenge.count, 32)
        XCTAssertEqual(challenge.domain, Support.secondHostDomain)
        let sent = try await envelope(link, by: phone, answering: challenge)
        // It crosses the wire as JSON.
        let received = try JSONDecoder().decode(EntityLinkAdmissionEnvelope.self, from: JSONEncoder().encode(sent))
        let result = try await EntityLinkAdmission.verify(
            envelope: received, owner: alice, identityDomain: cell.identityDomain, challenges: challenges, registry: secondHost)
        XCTAssertEqual(result.record.linkedIdentity.uuid, phone.uuid)

        // The same envelope a second time: whoever recorded it gets nothing.
        let replay = await refusal {
            _ = try await EntityLinkAdmission.verify(
                envelope: received, owner: alice, identityDomain: cell.identityDomain, challenges: challenges, registry: secondHost)
        }
        XCTAssertEqual(replay, .unknownOrExpiredChallenge)
        XCTAssertEqual(replay?.code, "link_admission_challenge_unknown_or_expired")
    }

    func testAProofAgainstAnotherChallengeIsRefusedAndTheChallengeIsStillSpent() async throws {
        let alice = await vault.makeIdentity(displayName: "alice-owner-key")
        let phone = await vault.makeIdentity(displayName: "alice-phone")
        let cell = await GeneralCell(owner: alice)
        let secondHost = IdentityLinkRegistry()
        await secondHost.bindOwnerKey(ownerUUID: alice.uuid, descriptor: try IdentityLinkProtocolService.descriptor(for: alice))
        let link = try await Support.linkOnFirstHost(phone, into: alice, domains: [cell.identityDomain], firstHost: IdentityLinkRegistry())
        let challenges = EntityLinkAdmissionChallenges()

        let first = try await challenges.issue(domain: Support.secondHostDomain)
        let second = try await challenges.issue(domain: Support.secondHostDomain)
        // Signed over the first challenge, sent as an answer to the second.
        var crossed = try await envelope(link, by: phone, answering: first)
        crossed.challengeID = second.challengeID
        let wrong = await refusal {
            _ = try await EntityLinkAdmission.verify(
                envelope: crossed, owner: alice, identityDomain: cell.identityDomain, challenges: challenges, registry: secondHost)
        }
        XCTAssertEqual(wrong, .invalidPresentation)
        // A right answer to the second challenge now comes too late: it was spent on the failure.
        let late = try await envelope(link, by: phone, answering: second)
        let spent = await refusal {
            _ = try await EntityLinkAdmission.verify(
                envelope: late, owner: alice, identityDomain: cell.identityDomain, challenges: challenges, registry: secondHost)
        }
        XCTAssertEqual(spent, .unknownOrExpiredChallenge)
    }

    func testAChallengeLivesFiveMinutes() async throws {
        let challenges = EntityLinkAdmissionChallenges()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let inTime = try await challenges.issue(domain: "host.example", now: start)
        let tooLate = try await challenges.issue(domain: "host.example", now: start)
        let policy = await challenges.consume(inTime.challengeID, now: start.addingTimeInterval(299))
        XCTAssertEqual(policy?.presentationChallenge, inTime.challenge)
        XCTAssertEqual(policy?.presentationDomain, "host.example")
        let expired = await challenges.consume(tooLate.challengeID, now: start.addingTimeInterval(300))
        XCTAssertNil(expired)
        let unknown = await challenges.consume("never-issued", now: start)
        XCTAssertNil(unknown)
    }

    func testTheNumberOfWaitingChallengesIsBounded() async throws {
        let challenges = EntityLinkAdmissionChallenges()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        for _ in 0..<EntityLinkAdmissionChallenges.capacity {
            _ = try await challenges.issue(domain: "host.example", now: start)
        }
        do {
            _ = try await challenges.issue(domain: "host.example", now: start)
            XCTFail("expected the host to stop handing out challenges")
        } catch let error as EntityLinkAdmissionError {
            XCTAssertEqual(error, .tooManyPendingChallenges)
        }
        // Once the waiting ones have run out, the host hands out again.
        _ = try await challenges.issue(domain: "host.example", now: start.addingTimeInterval(EntityLinkAdmissionChallenges.lifetime + 1))
    }
}
