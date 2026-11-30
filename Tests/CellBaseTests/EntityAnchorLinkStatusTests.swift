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

/// purpose://candidate.entitetsutvidelse.status-list (B3), at the anchor.
/// The anchor where links are made issues the signed status list; the anchor
/// on a host that admitted a link from elsewhere takes it. Both anchors run
/// the same steps.
final class EntityAnchorLinkStatusTests: XCTestCase {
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
            .appendingPathComponent("entity-link-status-\(UUID().uuidString)", isDirectory: true)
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

    private func action(_ keypath: String, _ value: ValueType = .null, on anchor: GeneralCell, by requester: Identity) async throws -> Object {
        let result = try await anchor.set(keypath: keypath, value: value, requester: requester)
        guard case let .object(object)? = result else { throw AdmissionTestError.unexpectedResult(String(describing: result)) }
        return object
    }

    private func statusList(from anchor: GeneralCell, by requester: Identity) async throws -> EntityLinkStatusEnvelope {
        let object = try await action("identityLinks.statusList", on: anchor, by: requester)
        guard object["status"] == .string("statusList"), let value = object["linkStatus"] else {
            throw AdmissionTestError.unexpectedResult(String(describing: object))
        }
        return try JSONDecoder().decode(EntityLinkStatusEnvelope.self, from: JSONEncoder().encode(value))
    }

    func testTheHomeAnchorIssuesTheListAndRevocationTakesTheCredentialOffIt() async throws {
        for scaffold in Scaffold.allCases {
            let tag = "[\(scaffold.rawValue)] status-list home"
            let entity = await SimulatedEntity.make("A-\(scaffold)")
            let anchor = await scaffold.anchor(owner: entity.owner)
            try await seal(anchor, owner: entity.owner)
            let phone = await entity.identity("phone")
            let envelope = try await Support.completionEnvelope(
                issuer: entity.owner, holder: phone, domains: [anchor.identityDomain], scopes: [IdentityLinkScope.sameEntity])
            let completed = try await action("identityLinks.completeEnrollment",
                try IdentityLinkProtocolService.value(from: envelope), on: anchor, by: entity.owner)
            XCTAssertEqual(completed["status"], .string("completed"), "\(tag): \(completed)")
            let record = try JSONDecoder().decode(
                IdentityLinkRecord.self, from: JSONEncoder().encode(try XCTUnwrap(completed["record"])))

            // Before the owner has pointed out who signs, there is no list.
            assertRefused(try await action("identityLinks.statusList", on: anchor, by: entity.owner),
                          code: "link_status_authority_not_designated_by_owner", tag)
            // A linked key is the entity, but it cannot point out who vouches for links.
            assertRefused(try await action("identityLinks.designateStatusAuthority", on: anchor, by: phone),
                          code: "link_status_authority_not_designated_by_owner", tag)
            let designated = try await action("identityLinks.designateStatusAuthority", on: anchor, by: entity.owner)
            XCTAssertEqual(designated["status"], .string("designated"), "\(tag): \(designated)")

            let ownerKey = try IdentityLinkProtocolService.descriptor(for: entity.owner)
            let first = try await statusList(from: anchor, by: phone)
            try await EntityLinkStatus.verify(first, ownerKey: ownerKey)
            XCTAssertEqual(first.list.validCredentialIDs, [envelope.sameEntityCredential.id], tag)
            XCTAssertNotEqual(first.designation.authority.uuid, entity.owner.uuid, "\(tag): the host's own status key signs, not the owner key")

            // The link made here needs no list on this host.
            let home = await anchor.authorizationDecision(requestedAccess: "r---", at: "person", for: phone)
            XCTAssertTrue(home.allowed, "\(tag): \(home.reason)")

            let revoked = try await action("identityLinks.revoke", .string(record.linkID), on: anchor, by: entity.owner)
            XCTAssertEqual(revoked["status"], .string("revoked"), tag)
            let second = try await statusList(from: anchor, by: entity.owner)
            try await EntityLinkStatus.verify(second, ownerKey: ownerKey)
            XCTAssertEqual(second.list.validCredentialIDs, [], tag)

            // The designation survives a restart; the list is signed afresh each time.
            let restored = try scaffold.restart(anchor)
            try await restored.installCellRuntimeBindingsForAccess()
            let third = try await statusList(from: restored, by: entity.owner)
            XCTAssertEqual(third.designation, first.designation, tag)
            await IdentityLinkRegistry.shared.clear(ownerUUID: entity.owner.uuid)
        }
    }

    func testAnAnchorThatAdmittedALinkUsesItOnlyWithAFreshListFromItsHome() async throws {
        for scaffold in Scaffold.allCases {
            let tag = "[\(scaffold.rawValue)] status-list next host"
            let entity = await SimulatedEntity.make("A-\(scaffold)")
            let anchor = await scaffold.anchor(owner: entity.owner)
            try await seal(anchor, owner: entity.owner)
            let phone = await entity.identity("phone")
            let link = try await Support.linkOnFirstHost(
                phone, into: entity.owner, domains: [anchor.identityDomain], firstHost: IdentityLinkRegistry())
            let admitted = try await present(link, by: phone, to: anchor, requester: phone)
            XCTAssertEqual(admitted["status"], .string("admitted"), "\(tag): \(admitted)")

            let unheard = await anchor.authorizationDecision(requestedAccess: "r---", at: "person", for: phone)
            XCTAssertFalse(unheard.allowed, tag)
            XCTAssertEqual(unheard.reasonCode, "linked_identity_status_list_stale", tag)

            // The entity's home: another host's status key, pointed out by the owner key.
            let homeKey = await entity.identity("home-host-status-key")
            let designation = try await EntityLinkStatus.designate(
                authority: try IdentityLinkProtocolService.descriptor(for: homeKey), owner: entity.owner)
            func homeSays(_ valid: [String]) async throws -> ValueType {
                try IdentityLinkProtocolService.value(from: EntityLinkStatusEnvelope(
                    designation: designation,
                    list: try await EntityLinkStatus.issue(ownerUUID: entity.owner.uuid, validCredentialIDs: valid, authority: homeKey)))
            }
            let accepted = try await action("identityLinks.acceptStatus", try await homeSays([link.credential.id]), on: anchor, by: entity.owner)
            XCTAssertEqual(accepted["status"], .string("accepted"), "\(tag): \(accepted)")
            let listed = await anchor.authorizationDecision(requestedAccess: "r---", at: "person", for: phone)
            XCTAssertTrue(listed.allowed, "\(tag): \(listed.reason)")

            // A list signed by a key the owner did not point out changes nothing.
            let stranger = await SimulatedEntity.make("B-\(scaffold)")
            let forged = EntityLinkStatusEnvelope(
                designation: designation,
                list: try await EntityLinkStatus.issue(ownerUUID: entity.owner.uuid, validCredentialIDs: [], authority: stranger.owner))
            assertRefused(try await action("identityLinks.acceptStatus", try IdentityLinkProtocolService.value(from: forged), on: anchor, by: entity.owner),
                          code: "link_status_list_not_signed_by_authority", tag)
            let still = await anchor.authorizationDecision(requestedAccess: "r---", at: "person", for: phone)
            XCTAssertTrue(still.allowed, tag)

            // The home takes the credential off its list.
            try await Task.sleep(nanoseconds: 1_100_000_000)
            _ = try await action("identityLinks.acceptStatus", try await homeSays([]), on: anchor, by: entity.owner)
            let off = await anchor.authorizationDecision(requestedAccess: "r---", at: "person", for: phone)
            XCTAssertFalse(off.allowed, tag)
            XCTAssertEqual(off.reasonCode, "linked_identity_not_on_status_list", tag)
            await IdentityLinkRegistry.shared.clear(ownerUUID: entity.owner.uuid)
        }
    }
}
#endif
