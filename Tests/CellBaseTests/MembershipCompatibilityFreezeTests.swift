// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
@_spi(HAVENRuntime) @testable import CellBase

final class MembershipCompatibilityFreezeTests: XCTestCase {
    private typealias Row = [String: Any]

    private func identity(_ label: String, uuid: String = UUID().uuidString) async -> Identity {
        let vault = EphemeralIdentityVault()
        var person = Identity(uuid, displayName: label, identityVault: vault)
        await vault.addIdentity(identity: &person, for: "private")
        return person
    }

    private struct Chat {
        let cell: ChatCell
        let owner: Identity
        let guest: Identity
    }

    private func invite(_ guest: Identity, to chat: Chat) async throws {
        _ = try await chat.cell.set(keypath: "audience.inviteIdentities",
                                    value: .list([.identity(guest.publicIdentitySnapshot())]), requester: chat.owner)
    }

    private func conditions(_ value: ValueType?) throws -> [String] {
        let items = try XCTUnwrap(ExploreContract.list(from: value))
        return try items.map { try XCTUnwrap(ExploreContract.string(from: $0)) }
    }

    private func acceptedChat(_ condition: String) async throws -> Chat {
        let owner = await identity("owner")
        let guest = await identity("guest")
        let cell = await ChatCell(owner: owner)
        let chat = Chat(cell: cell, owner: owner, guest: guest)
        let selected = try await cell.set(keypath: "audience.admissionConditions",
                                          value: .list([.string(condition)]), requester: owner)
        XCTAssertEqual(try conditions(selected), [condition])
        try await invite(guest, to: chat)
        let issued = try await cell.set(keypath: "audience.generateInvitationArtifacts", value: .bool(true), requester: owner)
        let artifact = try XCTUnwrap(ExploreContract.list(from: issued)?.first)
        let guestNode = await ChatCell(owner: guest)
        let reply = try await guestNode.set(keypath: "audience.generateInvitationAcceptance", value: artifact, requester: guest)
        let acceptance = try XCTUnwrap(reply)
        let result = try await cell.set(keypath: "audience.acceptInvitationArtifact",
                                        value: .object(["artifact": artifact, "acceptance": acceptance]), requester: guest)
        XCTAssertEqual(ExploreContract.string(from: ExploreContract.object(from: result)?["status"]), "accepted")
        return chat
    }

    private func request(_ cell: GeneralCell, as guest: Identity) async throws -> AgreementState {
        let template = try cell.agreementTemplate.publicDescriptorSnapshot()
        return await cell.addAgreement(template, for: guest)
    }

    private func sendAndRead(_ cell: ChatCell, as sender: Identity, text: String) async throws {
        let sent = try await cell.set(keypath: "sendMessage", value: .string(text), requester: sender)
        XCTAssertEqual(ExploreContract.string(from: ExploreContract.object(from: sent)?["status"]), "sent")
        let history = try await cell.get(keypath: "messages", requester: sender)
        let last = try XCTUnwrap(ExploreContract.list(from: history)?.last)
        let message = try XCTUnwrap(ExploreContract.object(from: last))
        XCTAssertEqual(ExploreContract.string(from: message["content"]), text)
        XCTAssertEqual(ExploreContract.string(from: message["ownerUUID"]), sender.uuid)
    }

    private func assertDenied(_ cell: GeneralCell, _ person: Identity,
                              read: String = "messages", write: String = "sendMessage") async throws {
        do {
            _ = try await cell.get(keypath: read, requester: person)
            XCTFail("Unexpected read of \(read)")
        } catch CellAuthorizationError.denied { }
        do {
            _ = try await cell.set(keypath: write, value: .string("denied"), requester: person)
            XCTFail("Unexpected write to \(write)")
        } catch CellAuthorizationError.denied { }
    }

    private func row<T: Encodable>(_ value: T) throws -> Row {
        try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? Row)
    }

    private func sortedJSON(_ value: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    }

    private func restore(_ data: Data, owner: Identity) async throws -> ChatCell {
        let cell = try JSONDecoder().decode(ChatCell.self, from: data)
        let bound = await cell.bindStoredOwnerToRuntimeIdentity(owner)
        XCTAssertTrue(bound)
        return cell
    }

    func testRestoredChatRetainsAcceptanceAndSignsFirstAgreement() async throws {
        let f = try await acceptedChat("invitationAccepted")
        let data = try JSONEncoder().encode(f.cell)
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? Row)
        let cell = try await restore(data, owner: f.owner)
        let restored = try row(cell)
        let records = try XCTUnwrap(restored["invitationRecordsByIdentityUUID"] as? [String: Row])
        let record = try XCTUnwrap(records[f.guest.uuid])
        XCTAssertEqual(record["status"] as? String, "accepted")
        let artifact = try XCTUnwrap(record["artifact"] as? Row)
        let invitationID = try XCTUnwrap(artifact["invitationID"] as? String)
        let acceptance = try XCTUnwrap(record["acceptance"] as? Row)
        let acceptanceID = try XCTUnwrap(acceptance["acceptanceID"] as? String)
        let consumed = try XCTUnwrap(restored["invitationConsumptionRecordsByInvitationID"] as? [String: Row])
        XCTAssertEqual(consumed[invitationID]?["acceptanceID"] as? String, acceptanceID)
        XCTAssertEqual(consumed[invitationID]?["inviteeIdentityUUID"] as? String, f.guest.uuid)
        let ledger = try XCTUnwrap(restored["invitationArtifactLedgerByInvitationID"] as? [String: Row])
        XCTAssertEqual(ledger[invitationID]?["state"] as? String, "consumed")
        // Identity decoding can materialize empty properties. Compare the
        // signing reference, and compare the signed payloads byte for byte.
        let index = try XCTUnwrap(restored["invitedIdentitiesByUUID"] as? [String: Row])
        for descriptor in [index[f.guest.uuid], record["identity"] as? Row] {
            let person = try JSONDecoder().decode(Identity.self, from: sortedJSON(XCTUnwrap(descriptor)))
            XCTAssertTrue(person.referencesSameSigningIdentity(as: f.guest))
        }
        let original = try XCTUnwrap(saved["invitationRecordsByIdentityUUID"] as? [String: Row])
        for key in ["artifact", "acceptance"] {
            XCTAssertEqual(try sortedJSON(XCTUnwrap(original[f.guest.uuid]?[key])),
                           try sortedJSON(XCTUnwrap(record[key])), key)
        }
        for key in ["invitationConsumptionRecordsByInvitationID", "invitationArtifactLedgerByInvitationID"] {
            XCTAssertEqual(try sortedJSON(XCTUnwrap(saved[key])), try sortedJSON(XCTUnwrap(restored[key])), key)
        }
        let selected = try await cell.get(keypath: "audience.admissionConditions", requester: f.owner)
        XCTAssertEqual(try conditions(selected), ["invitationAccepted"])
        XCTAssertEqual(cell.agreementAdmissionPolicy, .automaticWhenConditionsMet)
        try await assertDenied(cell, f.guest)
        let state = try await request(cell, as: f.guest)
        XCTAssertEqual(state, .signed)
        try await sendAndRead(cell, as: f.guest, text: "restored")
    }

    // The 026c8e7 keys predate this test. EphemeralIdentityVault cannot import
    // existing keys. Use one read-only vault per signer, as in ChatAgreementAdmissionTests.
    private struct LegacyFixture: Decodable {
        let revision: String
        let cell: ChatCell
        let contract: Contract
        let owner: LegacyKeys
        let guest: LegacyKeys
    }

    private struct LegacyKeys: Decodable, Sendable {
        let identity: Identity
        let signing: Data
        let keyAgreement: Data

        func restore() throws -> Identity {
            let signer = try Curve25519.Signing.PrivateKey(rawRepresentation: signing)
            let agreement = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: keyAgreement)
            guard identity.publicSecureKey?.compressedKey == signer.publicKey.rawRepresentation,
                  identity.publicKeyAgreementSecureKey?.compressedKey == agreement.publicKey.rawRepresentation else {
                throw IdentityVaultError.wrongVault
            }
            let restored = identity.publicIdentitySnapshot()
            restored.identityVault = LegacyVault(self)
            return restored
        }
    }

    // Only imports these throwaway keys. Never issues a replacement contract.
    private actor LegacyVault: IdentityVaultProtocol, IdentityKeyRoleProviderProtocol {
        let keys: LegacyKeys
        init(_ keys: LegacyKeys) { self.keys = keys }

        func initialize() async -> IdentityVaultProtocol { self }
        func addIdentity(identity: inout Identity, for identityContext: String) async { XCTFail("Read-only fixture") }
        func saveIdentity(_ identity: Identity) async { XCTFail("Read-only fixture") }
        func identity(for identityContext: String, makeNewIfNotFound: Bool) async -> Identity? {
            guard identityContext == "private" else { return nil }
            let identity = keys.identity.publicIdentitySnapshot()
            identity.identityVault = self
            return identity
        }
        func identity(forUUID uuid: String) async -> Identity? {
            guard uuid == keys.identity.uuid else { return nil }
            return await identity(for: "private", makeNewIfNotFound: false)
        }
        func identityExistInVault(_ identity: Identity) async -> Bool {
            keys.identity.referencesSameSigningIdentity(as: identity)
        }
        func privateKeyData(for identity: Identity, role: IdentityKeyRole) async throws -> Data? {
            guard keys.identity.referencesSameSigningIdentity(as: identity) else { throw IdentityVaultError.wrongVault }
            return role == .signing ? keys.signing : keys.keyAgreement
        }
        func signMessageForIdentity(messageData: Data, identity: Identity) async throws -> Data {
            guard keys.identity.referencesSameSigningIdentity(as: identity) else { throw IdentityVaultError.wrongVault }
            return try Curve25519.Signing.PrivateKey(rawRepresentation: keys.signing).signature(for: messageData)
        }
        func verifySignature(signature: Data, messageData: Data, for identity: Identity) async throws -> Bool {
            IdentityPublicKeySignatureVerifier.verify(signature: signature, messageData: messageData, identity: identity)
        }
        func randomBytes64() async -> Data? { try? SecureRandom.data(count: 64) }
        func aquireKeyForTag(tag: String) async throws -> (key: String, iv: String) { throw IdentityVaultError.wrongVault }
    }

    // The v1 fixture uses generic friend/colleague paths. Substitute only the
    // expected chat paths and normalize the generated UUIDs, preserving order.
    private func assertWire(_ agreement: Agreement, template: String, paths: [String]) throws {
        let data = TestFixtures.loadJSON(named: "admission_fact_conditions_v1.json")
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? Row)
        XCTAssertEqual(root["version"] as? Int, 1)
        let templates = try XCTUnwrap(root["templates"] as? [String: [Row]])
        var expected = try XCTUnwrap(templates[template])
        var actual = try XCTUnwrap(row(agreement)["conditions"] as? [Row])
        guard actual.count == paths.count, expected.count == paths.count else {
            return XCTFail("Unexpected number of conditions for \(template)")
        }
        for i in paths.indices {
            var wire = try XCTUnwrap(actual[i]["condition"] as? Row)
            var reference = try XCTUnwrap(expected[i]["condition"] as? Row)
            let uuid = try XCTUnwrap(wire["uuid"] as? String)
            XCTAssertNotNil(UUID(uuidString: uuid))
            wire["uuid"] = try XCTUnwrap(reference["uuid"] as? String)
            reference["keypath"] = paths[i]
            actual[i]["condition"] = wire
            expected[i]["condition"] = reference
        }
        XCTAssertEqual(try sortedJSON(actual), try sortedJSON(expected))
    }

    func testLegacyContractStillAdmitsAndBothLookupsMatchWireV1() async throws {
        let data = TestFixtures.loadJSON(named: "legacy_chat_member_contract_026c8e7.json")
        let f = try JSONDecoder().decode(LegacyFixture.self, from: data)
        XCTAssertEqual(f.revision, "026c8e75bb8d86fd48f0e6dcfdb087552bee3f66")
        let owner = try f.owner.restore()
        let guest = try f.guest.restore()
        let instant = Date(timeIntervalSince1970: f.contract.issuedAt + 1)
        f.cell.authorizationClock = { instant }
        let bound = await f.cell.bindStoredOwnerToRuntimeIdentity(owner)
        XCTAssertTrue(bound)
        let member = "target.audience.admission.member"
        try assertWire(f.contract.agreement, template: "oneFact", paths: [member])
        try await sendAndRead(f.cell, as: guest, text: "legacy")
        let installed = await f.cell.currentAuthorizationSnapshot()
        XCTAssertEqual(installed.contracts.map(\.uuid), [f.contract.uuid])
        XCTAssertEqual(installed.contracts.first?.signature, f.contract.signature)

        // The legacy signature covers only member. Exercise both paths on a
        // fresh template without ever editing the signed agreement.
        let freshOwner = await identity("owner")
        let freshGuest = await identity("guest")
        let chat = await ChatCell(owner: freshOwner)
        _ = try await chat.set(keypath: "audience.admissionConditions",
                               value: .list([.string("member"), .string("invitationAccepted")]), requester: freshOwner)
        let advertised = try await chat.advertise(for: freshGuest)
        try assertWire(advertised.agreementTemplate, template: "twoFacts",
                       paths: [member, "target.audience.admission.invitationAccepted"])
    }

    func testBothFactsDenyDirectReadsForAllFourRoles() async throws {
        let f = try await acceptedChat("member")
        let pending = await identity("invited")
        let stranger = await identity("stranger")
        try await invite(pending, to: f)
        let records = try XCTUnwrap(row(f.cell)["invitationRecordsByIdentityUUID"] as? [String: Row])
        XCTAssertEqual(records[pending.uuid]?["status"] as? String, "pending")
        let state = try await request(f.cell, as: f.guest)
        XCTAssertEqual(state, .signed)
        try await sendAndRead(f.cell, as: f.guest, text: "member")
        for person in [f.owner, f.guest, pending, stranger] {
            for path in ["audience.admission.member", "audience.admission.invitationAccepted"] {
                do {
                    _ = try await f.cell.get(keypath: path, requester: person)
                    XCTFail("\(person.displayName) could read \(path)")
                } catch FlowError.denied { }
            }
        }
    }

    // Count calls inside the real scoped lookup. ChatCell is final and keeps
    // its evaluator private, so exercise the shared GeneralCell gate here.
    private actor Evaluations {
        private var member: Identity?
        private(set) var calls = 0

        func select(_ person: Identity) { member = person.publicIdentitySnapshot() }

        func evaluate(_ subject: VerifiedAdmissionSubject) -> Bool {
            calls += 1
            guard let member else { return false }
            return subject.matches(member)
        }
    }

    private final class Group: GeneralCell {
        let evaluations = Evaluations()
        var text = ""

        required init(owner: Identity) async {
            await super.init(owner: owner)
            agreementTemplate.conditions = []
            agreementTemplate.grants = [
                Grant(keypath: "text", permission: "rw--"),
                Grant(keypath: "isMember", permission: "r---")
            ]
        }

        required init(from decoder: Decoder) throws { try super.init(from: decoder) }

        override func installCellRuntimeBindingsForAccess() async throws {
            let string = ExploreContract.schema(type: "string")
            await registerGet(key: "text", owner: storedOwnerIdentity, returns: string) { [weak self] _ in
                .string(self?.text ?? "")
            }
            await registerSet(key: "text", owner: storedOwnerIdentity, input: string, returns: string) { [weak self] _, value in
                guard let self, case let .string(text) = value else { throw FlowError.denied }
                self.text = text
                return value
            }
            let counter = evaluations
            try await registerAdmissionFact(name: "member", keypath: "audience.admission.member") { subject in
                await counter.evaluate(subject)
            }
        }
    }

    private func makeGroup(owner: Identity, member: Identity) async throws -> Group {
        let cell = await Group(owner: owner)
        await cell.evaluations.select(member)
        try await cell.setAdmissionFacts(["member"], requester: owner)
        return cell
    }

    func testWrongKeyCannotProveMemberOrUseContractAndSkipsEvaluator() async throws {
        let f = try await acceptedChat("member")
        let other = await identity("other", uuid: f.guest.uuid)
        XCTAssertFalse(other.referencesSameSigningIdentity(as: f.guest))
        let group = try await makeGroup(owner: f.owner, member: f.guest)
        let impersonator = f.guest.publicIdentitySnapshot()
        impersonator.identityVault = other.identityVault
        let forged = try await request(group, as: impersonator)
        XCTAssertEqual(forged, .rejected)
        let initial = await group.evaluations.calls
        XCTAssertEqual(initial, 0)

        let state = try await request(group, as: f.guest)
        XCTAssertEqual(state, .signed)
        let before = await group.evaluations.calls
        XCTAssertGreaterThan(before, 0)
        for person in [other, impersonator] {
            try await assertDenied(group, person, read: "text", write: "text")
        }
        let after = await group.evaluations.calls
        XCTAssertEqual(after, before)

        // A different key can prove itself on a NEW request. The invitation
        // must still reject that principal even though its UUID matches.
        let wrong = try await request(f.cell, as: other)
        XCTAssertEqual(wrong, .rejected)
        let correct = try await request(f.cell, as: f.guest)
        XCTAssertEqual(correct, .signed)
        try await assertDenied(f.cell, other)
        try await sendAndRead(f.cell, as: f.guest, text: "right key")
    }

    // The invitation clock is Date(), independent of authorizationClock.
    // Recreate a saved acceptance from the past, including both signatures
    // and the matching consumption hash. A stale hash alone would also deny.
    private func historicalChat(_ f: Chat, expiresAt: String) async throws -> ChatCell {
        var saved = try row(f.cell)
        var records = try XCTUnwrap(saved["invitationRecordsByIdentityUUID"] as? [String: Row])
        var record = try XCTUnwrap(records[f.guest.uuid])
        let decoder = JSONDecoder()
        var artifact = try decoder.decode(ChatInvitationArtifact.self, from: sortedJSON(XCTUnwrap(record["artifact"])))
        var acceptance = try decoder.decode(ChatInvitationAcceptance.self, from: sortedJSON(XCTUnwrap(record["acceptance"])))
        artifact.createdAt = "2020-01-01T00:00:00Z"
        artifact.expiresAt = expiresAt
        var group = try XCTUnwrap(saved["groupInvitations"] as? Row)
        var invitations = try XCTUnwrap(group["invitations"] as? [Row])
        let index = try XCTUnwrap(invitations.firstIndex { ($0["subjectUUID"] as? String) == f.guest.uuid })
        invitations[index]["expiresAt"] = try XCTUnwrap(ISO8601DateFormatter().date(from: expiresAt)).timeIntervalSinceReferenceDate
        group["invitations"] = invitations
        saved["groupInvitations"] = group
        let ownerSignature = try await f.owner.sign(data: artifact.canonicalPayloadData())
        artifact.proof?.signature = try XCTUnwrap(ownerSignature)
        acceptance.createdAt = "2020-01-02T00:00:00Z"
        acceptance.invitationHash = try ChatInvitationProofUtility.invitationHash(for: artifact)
        let guestSignature = try await f.guest.sign(data: acceptance.canonicalPayloadData())
        acceptance.proof?.signature = try XCTUnwrap(guestSignature)
        record["createdAt"] = artifact.createdAt
        record["updatedAt"] = acceptance.createdAt
        record["artifact"] = try row(artifact)
        record["acceptance"] = try row(acceptance)
        records[f.guest.uuid] = record
        saved["invitationRecordsByIdentityUUID"] = records

        var consumed = try XCTUnwrap(saved["invitationConsumptionRecordsByInvitationID"] as? [String: Row])
        var entry = try XCTUnwrap(consumed[artifact.invitationID])
        entry["artifactHash"] = acceptance.invitationHash.base64EncodedString()
        entry["consumedAt"] = acceptance.createdAt
        consumed[artifact.invitationID] = entry
        saved["invitationConsumptionRecordsByInvitationID"] = consumed
        // ChatCell rebuilds this derived ledger from the records on decode.
        saved.removeValue(forKey: "invitationArtifactLedgerByInvitationID")
        return try await restore(sortedJSON(saved), owner: f.owner)
    }

    func testExpiredArtifactDeniesFirstAgreementForInvitationAcceptedAndMember() async throws {
        let f = try await acceptedChat("invitationAccepted")
        let valid = try await historicalChat(f, expiresAt: "2099-01-01T00:00:00Z")
        let control = try await request(valid, as: f.guest)
        XCTAssertEqual(control, .signed)
        try await sendAndRead(valid, as: f.guest, text: "valid")

        let expired = try await historicalChat(f, expiresAt: "2020-01-08T00:00:00Z")
        let strict = try await request(expired, as: f.guest)
        XCTAssertEqual(strict, .rejected)
        try await assertDenied(expired, f.guest)
        _ = try await expired.set(keypath: "audience.admissionConditions", value: .list([.string("member")]),
                                  requester: f.owner)
        let member = try await request(expired, as: f.guest)
        XCTAssertEqual(member, .rejected)
        try await assertDenied(expired, f.guest)
    }

    func testStrictRenewalUsesDisplacedSignedAcceptanceAfterDeadline() async throws {
        let f = try await acceptedChat("invitationAccepted")
        let deadline = try XCTUnwrap(f.cell.localGroupInvitations.first?.expiresAt)
        f.cell.authorizationClock = { deadline.addingTimeInterval(-1) }
        f.cell.agreementTemplate.duration = 60
        let admitted = try await request(f.cell, as: f.guest)
        XCTAssertEqual(admitted, .signed)
        let other = await identity("second", uuid: f.guest.uuid)
        try await invite(other, to: f)
        let restored = try await restore(JSONEncoder().encode(f.cell), owner: f.owner)
        restored.authorizationClock = { deadline.addingTimeInterval(61) }
        try await assertDenied(restored, f.guest)
        let renewed = try await request(restored, as: f.guest)
        XCTAssertEqual(renewed, .signed)
        try await sendAndRead(restored, as: f.guest, text: "renewed")
        let unsigned = try await request(restored, as: other)
        XCTAssertEqual(unsigned, .rejected)
        try await assertDenied(restored, other)
    }

    func testNewChatInvitationKeepsOtherKeysSignedAcceptanceAfterRestore() async throws {
        let f = try await acceptedChat("invitationAccepted")
        let admitted = try await request(f.cell, as: f.guest)
        XCTAssertEqual(admitted, .signed)
        let other = await identity("second", uuid: f.guest.uuid)
        try await invite(other, to: f)
        try await sendAndRead(f.cell, as: f.guest, text: "first")
        let restored = try await restore(JSONEncoder().encode(f.cell), owner: f.owner)
        try await sendAndRead(restored, as: f.guest, text: "restored")
        let unsigned = try await request(restored, as: other)
        XCTAssertEqual(unsigned, .rejected)
        try await assertDenied(restored, other)
    }

    func testGeneralCellMembershipQueriesAndRemoval() async throws {
        let owner = await identity("owner")
        let member = await identity("member")
        let stranger = await identity("stranger")
        let other = await identity("wrong key", uuid: member.uuid)
        let cell = try await makeGroup(owner: owner, member: member)
        let state = try await request(cell, as: member)
        XCTAssertEqual(state, .signed)

        func check(_ subject: Identity, by requester: Identity, identity: Bool, uuid: Bool) async {
            let byIdentity = await cell.isMember(identity: subject, requester: requester)
            let byUUID = await cell.isMember(uuid: subject.uuid, requester: requester)
            let context = "\(subject.displayName) queried by \(requester.displayName)"
            XCTAssertEqual(byIdentity, identity, context)
            XCTAssertEqual(byUUID, uuid, context)
        }

        // Ownership grants access but is not itself a membership contract.
        await check(owner, by: owner, identity: false, uuid: false)
        await check(member, by: owner, identity: true, uuid: false)
        await check(member, by: member, identity: true, uuid: true)
        for person in [stranger, other] {
            await check(person, by: owner, identity: false, uuid: false)
            await check(person, by: person, identity: false, uuid: false)
            await check(member, by: person, identity: false, uuid: false)
            try await assertDenied(cell, person, read: "text", write: "text")
        }
        // UUID lookup proves only the requester. Both keys have this UUID.
        await check(other, by: member, identity: false, uuid: true)
        _ = try await cell.set(keypath: "text", value: .string("member"), requester: member)
        let read = try await cell.get(keypath: "text", requester: member)
        XCTAssertEqual(ExploreContract.string(from: read), "member")
        let before = await cell.currentAuthorizationSnapshot()
        XCTAssertEqual(before.contracts.map { $0.subject.uuid }, [member.uuid])
        XCTAssertEqual(before.members.map(\.uuid), [member.uuid])

        await cell.removeMember(uuid: member.uuid, requester: owner)
        let removed = await cell.currentAuthorizationSnapshot()
        XCTAssertTrue(removed.contracts.isEmpty)
        XCTAssertTrue(removed.members.isEmpty)
        await check(member, by: owner, identity: false, uuid: false)
        await check(member, by: member, identity: false, uuid: false)
        try await assertDenied(cell, member, read: "text", write: "text")
        _ = try await cell.set(keypath: "text", value: .string("owner"), requester: owner)
        let retained = try await cell.get(keypath: "text", requester: owner)
        XCTAssertEqual(ExploreContract.string(from: retained), "owner")
    }

    func testRemovedChatGuestIsDeniedUntilInvitedAgain() async throws {
        let f = try await acceptedChat("member")
        let instant = Date()
        f.cell.authorizationClock = { instant }
        let first = try await request(f.cell, as: f.guest)
        XCTAssertEqual(first, .signed)
        try await sendAndRead(f.cell, as: f.guest, text: "before removal")
        let before = await f.cell.currentAuthorizationSnapshot()
        let old = try XCTUnwrap(before.contracts.first)

        await f.cell.removeMember(uuid: f.guest.uuid, requester: f.owner)
        let removed = await f.cell.currentAuthorizationSnapshot()
        XCTAssertTrue(removed.contracts.isEmpty)
        XCTAssertTrue(removed.members.isEmpty)
        let cutoff = try XCTUnwrap(removed.revokedBefore[f.guest.uuid])
        try await assertDenied(f.cell, f.guest)
        try await sendAndRead(f.cell, as: f.owner, text: "owner retains access")

        let client = await GeneralCell(owner: f.guest)
        let denied = try await client.attach(emitter: f.cell, label: "chat", requester: f.guest)
        XCTAssertEqual(denied, .signContract)
        let stillRemoved = await f.cell.currentAuthorizationSnapshot()
        XCTAssertTrue(stillRemoved.contracts.isEmpty)
        try await assertDenied(f.cell, f.guest)
        try await invite(f.guest, to: f)
        let state = try await client.attach(emitter: f.cell, label: "chat", requester: f.guest)
        XCTAssertEqual(state, .connected)
        let after = await f.cell.currentAuthorizationSnapshot()
        XCTAssertEqual(after.contracts.count, 1)
        let replacement = try XCTUnwrap(after.contracts.first)
        XCTAssertNotEqual(replacement.uuid, old.uuid)
        XCTAssertGreaterThan(replacement.issuedAt, cutoff)
        XCTAssertTrue(replacement.subject.referencesSameSigningIdentity(as: f.guest))
        try await sendAndRead(f.cell, as: f.guest, text: "back after reinvitation")
    }
}
