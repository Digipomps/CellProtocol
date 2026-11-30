// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@testable import CellBase
#if os(macOS)
#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif

/// purpose://candidate.entitetsutvidelse.credential-admits (B1), at the anchor.
/// test.utvidelse.portable-admit: the anchor on a host that never saw the link
/// ceremony hands out a challenge, verifies the credential, stores the link
/// and keeps it across a restart. Both anchors run the same steps.
final class EntityAnchorLinkAdmissionTests: XCTestCase {
    private typealias Support = EntityExtensionTestSupport
    private var previousVault: IdentityVaultProtocol?
    private var previousDocumentRoot: String?
    private var previousResolver: CellResolverProtocol?
    private var previousKey: Data?
    private var previousDebug = false
    private var root: URL!

    override func setUp() async throws {
        previousVault = CellBase.defaultIdentityVault
        previousDocumentRoot = CellBase.documentRootPath
        previousResolver = CellBase.defaultCellResolver
        previousKey = CellBase.persistedCellMasterKey
        previousDebug = CellBase.debugValidateAccessForEverything
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("entity-link-admission-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        CellBase.documentRootPath = root.path
        CellBase.persistedCellMasterKey = Data(repeating: 0x67, count: 32)
        CellBase.defaultCellResolver = MockCellResolver()
        CellBase.defaultIdentityVault = MockIdentityVault()
        CellBase.debugValidateAccessForEverything = false
    }

    override func tearDown() async throws {
        CellBase.defaultIdentityVault = previousVault
        CellBase.documentRootPath = previousDocumentRoot
        CellBase.defaultCellResolver = previousResolver
        CellBase.persistedCellMasterKey = previousKey
        CellBase.debugValidateAccessForEverything = previousDebug
        await IdentityLinkRuntimePolicy.shared.reset()
        try? FileManager.default.removeItem(at: root)
    }

    private enum Scaffold: String, CaseIterable {
        case local = "CellApple (personlig scaffold)"
        case cloud = "CellVapor (skyscaffold)"

        func anchor(owner: Identity) async -> GeneralCell {
            switch self {
            case .local: return await AppleEntityAnchorCell(owner: owner)
            case .cloud: return await VaporEntityAnchorCell(owner: owner)
            }
        }

        func restart(_ anchor: GeneralCell) throws -> GeneralCell {
            let snapshot = try JSONEncoder().encode(anchor)
            switch self {
            case .local: return try JSONDecoder().decode(AppleEntityAnchorCell.self, from: snapshot)
            case .cloud: return try JSONDecoder().decode(VaporEntityAnchorCell.self, from: snapshot)
            }
        }
    }

    private enum AdmissionTestError: Error { case unexpectedResult(String) }

    private func seal(_ anchor: GeneralCell, owner: Identity) async throws {
        let result = try await anchor.set(keypath: "identityLinks.genesis", value: .string("onboarding"), requester: owner)
        guard case let .object(object)? = result, object["status"] == .string("sealed") else {
            throw AdmissionTestError.unexpectedResult(String(describing: result))
        }
    }

    private func challenge(from anchor: GeneralCell, requester: Identity) async throws -> EntityLinkAdmissionChallenge {
        let result = try await anchor.set(keypath: "identityLinks.admissionChallenge", value: .null, requester: requester)
        guard case let .object(object)? = result, object["status"] == .string("challenge"),
              let value = object["admissionChallenge"] else {
            throw AdmissionTestError.unexpectedResult(String(describing: result))
        }
        return try JSONDecoder().decode(EntityLinkAdmissionChallenge.self, from: JSONEncoder().encode(value))
    }

    /// The holder answers the anchor's challenge; `requester` hands the answer in.
    private func present(
        _ link: Support.PortableLink, by holder: Identity, to anchor: GeneralCell, requester: Identity
    ) async throws -> Object {
        let challenge = try await challenge(from: anchor, requester: requester)
        let envelope = EntityLinkAdmissionEnvelope(
            challengeID: challenge.challengeID, credential: link.credential,
            presentation: try await Support.presentation(of: link, by: holder, challenge: challenge.challenge, domain: challenge.domain),
            issuerIdentity: link.issuer)
        return try await send(envelope, to: anchor, requester: requester)
    }

    private func send(_ envelope: EntityLinkAdmissionEnvelope, to anchor: GeneralCell, requester: Identity) async throws -> Object {
        let result = try await anchor.set(
            keypath: "identityLinks.admit", value: try IdentityLinkProtocolService.value(from: envelope), requester: requester)
        guard case let .object(object)? = result else { throw AdmissionTestError.unexpectedResult(String(describing: result)) }
        return object
    }

    private func assertRefused(_ object: Object, code: String, _ tag: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(object["status"], .string("error"), tag, file: file, line: line)
        guard case let .string(message)? = object["message"] else { return XCTFail("\(tag): no message", file: file, line: line) }
        XCTAssertTrue(message.contains(code), "\(tag): \(message)", file: file, line: line)
    }

    func testAnchorAdmitsALinkMadeOnAnotherHostAndKeepsItAcrossRestart() async throws {
        for scaffold in Scaffold.allCases {
            let tag = "[\(scaffold.rawValue)] portable-admit"
            let entity = await SimulatedEntity.make("A-\(scaffold)")
            let anchor = await scaffold.anchor(owner: entity.owner)
            try await seal(anchor, owner: entity.owner)
            let phone = await entity.identity("phone")
            let homeKey = await entity.identity("home-host-status-key")
            // Linked on the first host; this host's registry has never seen it.
            let link = try await Support.linkOnFirstHost(
                phone, into: entity.owner, domains: [anchor.identityDomain], firstHost: IdentityLinkRegistry())

            let before = await anchor.authorizationDecision(requestedAccess: "r---", at: "person", for: phone)
            XCTAssertFalse(before.allowed, tag)

            await IdentityLinkRuntimePolicy.shared.install(
                requireFreshAuthEvidence: false, freshAuthVerifier: nil, hostAudience: "second-host.example", hostOrigin: "https://second-host.example")
            // The phone itself asks and answers: no key this host knows takes part.
            let issued = try await challenge(from: anchor, requester: phone)
            XCTAssertEqual(issued.domain, "second-host.example", "\(tag): the host names itself, the presenter does not")
            let envelope = EntityLinkAdmissionEnvelope(
                challengeID: issued.challengeID, credential: link.credential,
                presentation: try await Support.presentation(of: link, by: phone, challenge: issued.challenge, domain: issued.domain),
                issuerIdentity: link.issuer,
                status: try await Support.homeStatus(of: entity.owner, valid: [link.credential.id], signedBy: homeKey))
            let admitted = try await send(envelope, to: anchor, requester: phone)
            XCTAssertEqual(admitted["status"], .string("admitted"), "\(tag): \(admitted)")
            let record = try JSONDecoder().decode(
                IdentityLinkRecord.self, from: JSONEncoder().encode(try XCTUnwrap(admitted["record"])))
            XCTAssertEqual(record.linkID, EntityLinkAdmission.linkID(forCredentialID: link.credential.id), tag)
            XCTAssertEqual(record.linkedIdentity.uuid, phone.uuid, tag)

            let after = await anchor.authorizationDecision(requestedAccess: "r---", at: "person", for: phone)
            print("ENTITY-EXTENSION portable-admit \(scaffold) phone alone: allowed=\(after.allowed) code=\(after.reasonCode ?? "-")")
            XCTAssertTrue(after.allowed, "\(tag): \(after.reason)")
            XCTAssertEqual(after.reasonCode, "linked_identity_proof", tag)

            // The same envelope again is refused: its challenge is spent.
            assertRefused(try await send(envelope, to: anchor, requester: phone),
                          code: "link_admission_challenge_unknown_or_expired", tag)

            // After a restart the host still knows the link. It needs the entity's word again before using it:
            // a status list is not kept across a restart.
            await IdentityLinkRegistry.shared.clear(ownerUUID: entity.owner.uuid)
            let restored = try scaffold.restart(anchor)
            try await restored.installCellRuntimeBindingsForAccess()
            let links = await IdentityLinkRegistry.shared.activeLinks(ownerUUID: entity.owner.uuid)
            XCTAssertTrue(links.contains(record), tag)
            let unheard = await restored.authorizationDecision(requestedAccess: "r---", at: "person", for: phone)
            XCTAssertEqual(unheard.reasonCode, "linked_identity_status_list_stale", tag)
            try await Support.nextHostHears(of: entity.owner, valid: [link.credential.id], signedBy: homeKey)
            let restoredDecision = await restored.authorizationDecision(requestedAccess: "r---", at: "person", for: phone)
            XCTAssertTrue(restoredDecision.allowed, "\(tag) after restart: \(restoredDecision.reason)")

            // Revoked here, it stays revoked however often the credential is shown.
            let revoked = try await restored.set(keypath: "identityLinks.revoke", value: .string(record.linkID), requester: entity.owner)
            guard case let .object(revokedObject)? = revoked else { return XCTFail("\(tag): no revoke result") }
            XCTAssertEqual(revokedObject["status"], .string("revoked"), tag)
            let again = try await present(link, by: phone, to: restored, requester: phone)
            XCTAssertEqual(again["status"], .string("error"), "\(tag): \(again)")
            let afterRevocation = await restored.authorizationDecision(requestedAccess: "r---", at: "person", for: phone)
            XCTAssertFalse(afterRevocation.allowed, tag)

            await IdentityLinkRuntimePolicy.shared.reset()
            await IdentityLinkRegistry.shared.clear(ownerUUID: entity.owner.uuid)
        }
    }

    /// Kjetil 2026-11-30: two entries are open to any key. Nothing else is,
    /// and a proof that does not hold changes nothing.
    func testOnlyTheTwoAdmissionEntriesAreOpenToAKeyTheHostDoesNotKnow() async throws {
        for scaffold in Scaffold.allCases {
            let tag = "[\(scaffold.rawValue)] open entries"
            let entity = await SimulatedEntity.make("A-\(scaffold)")
            let anchor = await scaffold.anchor(owner: entity.owner)
            try await seal(anchor, owner: entity.owner)
            let stranger = await SimulatedEntity.make("B-\(scaffold)")
            let strangersPhone = await stranger.identity("phone")

            // Everything else under identityLinks stays shut, for reading and for writing.
            for closed in ["identityLinks.revoke", "identityLinks.completeEnrollment", "identityLinks.approveEnrollment",
                           "identityLinks.genesis", "identityLinks.designateStatusAuthority", "identityLinks.statusList",
                           "identityLinks.acceptStatus", "identityLinks.records.anything", "person.headline"] {
                let write = await anchor.authorizationDecision(requestedAccess: "-w--", at: closed, for: stranger.owner)
                XCTAssertFalse(write.allowed, "\(tag): \(closed) write")
                let read = await anchor.authorizationDecision(requestedAccess: "r---", at: closed, for: stranger.owner)
                XCTAssertFalse(read.allowed, "\(tag): \(closed) read")
            }
            for open in ["identityLinks.admissionChallenge", "identityLinks.admit"] {
                let write = await anchor.authorizationDecision(requestedAccess: "-w--", at: open, for: stranger.owner)
                XCTAssertTrue(write.allowed, "\(tag): \(open) write")
                let read = await anchor.authorizationDecision(requestedAccess: "r---", at: open, for: stranger.owner)
                XCTAssertFalse(read.allowed, "\(tag): \(open) read")
            }

            // The stranger gets a challenge, and a credential its own entity issued gets it nowhere.
            let foreign = try await Support.linkOnFirstHost(
                strangersPhone, into: stranger.owner, domains: [anchor.identityDomain], firstHost: IdentityLinkRegistry())
            let storedBefore = try await anchor.get(keypath: "identityLinks", requester: entity.owner)
            assertRefused(try await present(foreign, by: strangersPhone, to: anchor, requester: strangersPhone),
                          code: "link_credential_issuer_is_not_the_entity", tag)
            // Nor does a status list its own entity signed, handed in beside the proof.
            let issued = try await challenge(from: anchor, requester: strangersPhone)
            let withOwnList = EntityLinkAdmissionEnvelope(
                challengeID: issued.challengeID, credential: foreign.credential,
                presentation: try await Support.presentation(of: foreign, by: strangersPhone, challenge: issued.challenge, domain: issued.domain),
                issuerIdentity: foreign.issuer,
                status: try await Support.homeStatus(of: stranger.owner, valid: [foreign.credential.id], signedBy: strangersPhone))
            assertRefused(try await send(withOwnList, to: anchor, requester: strangersPhone), code: "link_status_wrong_entity", tag)
            let storedAfter = try await anchor.get(keypath: "identityLinks", requester: entity.owner)
            XCTAssertEqual(try CanonicalPayloadEncoder.data(for: storedAfter), try CanonicalPayloadEncoder.data(for: storedBefore), tag)
            let held = await IdentityLinkRegistry.shared.heldStatus(ownerUUID: entity.owner.uuid)
            XCTAssertNil(held, tag)
            let decision = await anchor.authorizationDecision(requestedAccess: "r---", at: "person", for: strangersPhone)
            XCTAssertFalse(decision.allowed, tag)

            // One key cannot take all the challenges the host is willing to keep waiting.
            var refusedAt: Int?
            for attempt in 1...(EntityLinkAdmissionChallenges.capacityPerRequester + 2) {
                let result = try await anchor.set(keypath: "identityLinks.admissionChallenge", value: .null, requester: stranger.owner)
                if case let .object(object)? = result, object["status"] == .string("error") { refusedAt = attempt; break }
            }
            XCTAssertEqual(refusedAt, EntityLinkAdmissionChallenges.capacityPerRequester + 1, tag)
            _ = try await challenge(from: anchor, requester: entity.owner)
            await IdentityLinkRegistry.shared.clear(ownerUUID: entity.owner.uuid)
        }
    }

    // test.utvidelse.host-sets-audience
    // purpose://candidate.entitetsutvidelse.issued-with-fresh-passkey (B2)
    func testTheHostNotTheEnvelopeSaysWhoTheHostIs() async throws {
        for scaffold in Scaffold.allCases {
            let tag = "[\(scaffold.rawValue)] host-sets-audience"
            let entity = await SimulatedEntity.make("A-\(scaffold)")
            let anchor = await scaffold.anchor(owner: entity.owner)
            try await seal(anchor, owner: entity.owner)
            let phone = await entity.identity("phone")
            await IdentityLinkRuntimePolicy.shared.install(
                requireFreshAuthEvidence: false, freshAuthVerifier: nil,
                hostAudience: "second-host.example", hostOrigin: "https://second-host.example")

            func complete(audience: String, origin: String? = nil) async throws -> Object {
                let envelope = try await Support.completionEnvelope(
                    issuer: entity.owner, holder: phone, domains: [anchor.identityDomain],
                    scopes: [IdentityLinkScope.sameEntity], audience: audience, origin: origin)
                let result = try await anchor.set(keypath: "identityLinks.completeEnrollment",
                    value: try IdentityLinkProtocolService.value(from: envelope), requester: entity.owner)
                guard case let .object(object)? = result else { throw AdmissionTestError.unexpectedResult(String(describing: result)) }
                return object
            }

            // Every signature holds; the ceremony was made for another host and says so itself.
            let otherHost = try await complete(audience: "staging.haven.digipomps.org")
            print("ENTITY-EXTENSION host-sets-audience \(scaffold) other audience: \(String(describing: otherHost["message"]))")
            assertRefused(otherHost, code: "audienceMismatch", tag)
            assertRefused(try await complete(audience: "second-host.example", origin: "https://elsewhere.example"),
                          code: "originMismatch", tag)
            let refused = await anchor.authorizationDecision(requestedAccess: "r---", at: "person", for: phone)
            XCTAssertFalse(refused.allowed, tag)

            let here = try await complete(audience: "second-host.example")
            XCTAssertEqual(here["status"], .string("completed"), "\(tag): \(here)")
            let allowed = await anchor.authorizationDecision(requestedAccess: "r---", at: "person", for: phone)
            XCTAssertTrue(allowed.allowed, tag)

            await IdentityLinkRuntimePolicy.shared.reset()
            await IdentityLinkRegistry.shared.clear(ownerUUID: entity.owner.uuid)
        }
    }

    func testAnchorRefusesACredentialTheEntityDidNotIssue() async throws {
        for scaffold in Scaffold.allCases {
            let tag = "[\(scaffold.rawValue)] portable-negative"
            let entity = await SimulatedEntity.make("A-\(scaffold)")
            let anchor = await scaffold.anchor(owner: entity.owner)
            try await seal(anchor, owner: entity.owner)
            // Another entity links its own phone and names this anchor's domain.
            let stranger = await SimulatedEntity.make("B-\(scaffold)")
            let strangersPhone = await stranger.identity("phone")
            let foreign = try await Support.linkOnFirstHost(
                strangersPhone, into: stranger.owner, domains: [anchor.identityDomain], firstHost: IdentityLinkRegistry())

            assertRefused(try await present(foreign, by: strangersPhone, to: anchor, requester: entity.owner),
                          code: "link_credential_issuer_is_not_the_entity", tag)
            let decision = await anchor.authorizationDecision(requestedAccess: "r---", at: "person", for: strangersPhone)
            XCTAssertFalse(decision.allowed, tag)
            let links = await IdentityLinkRegistry.shared.activeLinks(ownerUUID: entity.owner.uuid)
            XCTAssertFalse(links.contains { $0.linkedIdentity.uuid == strangersPhone.uuid }, tag)
            await IdentityLinkRegistry.shared.clear(ownerUUID: entity.owner.uuid)
        }
    }
}
#endif
