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

/// A chat admits a guest only through its Agreement: the owner picks the
/// conditions, the guest meets them, and the host signs the contract.
final class ChatAgreementAdmissionTests: XCTestCase {
    private var previousVault: IdentityVaultProtocol?

    override func setUp() {
        super.setUp()
        previousVault = CellBase.defaultIdentityVault
    }

    override func tearDown() {
        CellBase.defaultIdentityVault = previousVault
        super.tearDown()
    }

    private enum FixtureError: Error { case missingArtifact, missingAcceptance }

    private func names(_ value: ValueType?) throws -> [String] {
        let items = try XCTUnwrap(ExploreContract.list(from: value))
        return try items.map { try XCTUnwrap(ExploreContract.string(from: $0)) }
    }

    private func identity(_ label: String) async -> Identity {
        let vault = EphemeralIdentityVault()
        var identity = Identity(UUID().uuidString, displayName: label, identityVault: vault)
        await vault.addIdentity(identity: &identity, for: "private")
        return identity
    }

    private struct Fixture {
        let owner: Identity
        let guest: Identity
        let stranger: Identity
        let cell: ChatCell
        let artifact: Object
        let acceptance: Object
    }

    private func makeFixture(conditions: [String]) async throws -> Fixture {
        let owner = await identity("owner")
        let guest = await identity("guest")
        let stranger = await identity("stranger")
        CellBase.defaultIdentityVault = owner.identityVault
        let cell = await ChatCell(owner: owner)

        let applied = try await cell.set(keypath: "audience.admissionConditions", value: .list(conditions.map(ValueType.string)), requester: owner)
        XCTAssertEqual(try names(applied), conditions)
        _ = try await cell.set(keypath: "audience.inviteIdentities", value: .list([.identity(guest.publicIdentitySnapshot())]), requester: owner)
        guard case let .list(artifacts)? = try await cell.set(keypath: "audience.generateInvitationArtifacts", value: .bool(true), requester: owner),
              case let .object(artifact)? = artifacts.first else {
            throw FixtureError.missingArtifact
        }
        // The guest signs the acceptance on its own node; any ChatCell can build it.
        let guestNode = await ChatCell(owner: guest)
        guard case let .object(acceptance)? = try await guestNode.set(keypath: "audience.generateInvitationAcceptance", value: .object(artifact), requester: guest) else {
            throw FixtureError.missingAcceptance
        }
        return Fixture(owner: owner, guest: guest, stranger: stranger, cell: cell, artifact: artifact, acceptance: acceptance)
    }

    /// What a guest sends: the advertised template with the grants it wants.
    private func request(from cell: ChatCell, requester: Identity) async throws -> Agreement {
        // Round-trip through the wire so the guest sends exactly what it was advertised.
        let advertised = try await cell.advertise(for: requester)
        let data = try JSONEncoder().encode(advertised)
        return try JSONDecoder().decode(AnyCell.self, from: data).agreementTemplate
    }

    func testInvitationConditionAdmitsTheInviteeAndRevocationEndsAccess() async throws {
        let f = try await makeFixture(conditions: ["invitationAccepted"])
        let presented = try await f.cell.set(
            keypath: "audience.acceptInvitationArtifact",
            value: .object(["artifact": .object(f.artifact), "acceptance": .object(f.acceptance)]),
            requester: f.guest
        )
        guard case let .object(presentedObject)? = presented else {
            return XCTFail("invitee could not present its own proof: \(String(describing: presented))")
        }
        XCTAssertEqual(ExploreContract.string(from: presentedObject["status"]), "accepted")

        let state = await f.cell.addAgreement(try await request(from: f.cell, requester: f.guest), for: f.guest)
        XCTAssertEqual(state, .signed)
        let canSend = await f.cell.validateAccess("-w--", at: "sendMessage", for: f.guest)
        XCTAssertTrue(canSend)
        let sent = try await f.cell.set(keypath: "sendMessage", value: .string("hei"), requester: f.guest)
        guard case let .object(sentObject)? = sent else { return XCTFail("guest could not send") }
        XCTAssertEqual(ExploreContract.string(from: sentObject["status"]), "sent")

        let strangerState = await f.cell.addAgreement(try await request(from: f.cell, requester: f.stranger), for: f.stranger)
        XCTAssertEqual(strangerState, .rejected)

        _ = try await f.cell.set(keypath: "audience.revokeInvites", value: .list([.string(f.guest.uuid)]), requester: f.owner)
        let canSendAfterRevoke = await f.cell.validateAccess("-w--", at: "sendMessage", for: f.guest)
        XCTAssertFalse(canSendAfterRevoke)
        do {
            _ = try await f.cell.set(keypath: "sendMessage", value: .string("after"), requester: f.guest)
            XCTFail("Revoked invitee could still send")
        } catch CellAuthorizationError.denied { }
    }

    func testInvitationConditionRejectsAGuestThatDidNotPresentProof() async throws {
        let f = try await makeFixture(conditions: ["invitationAccepted"])
        let state = await f.cell.addAgreement(try await request(from: f.cell, requester: f.guest), for: f.guest)
        XCTAssertEqual(state, .rejected)
    }

    func testOwnerAcceptedMemberMeetsMemberConditionButNotInvitationCondition() async throws {
        let f = try await makeFixture(conditions: ["member"])
        _ = try await f.cell.set(keypath: "audience.acceptInvites", value: .list([.string(f.guest.uuid)]), requester: f.owner)
        let state = await f.cell.addAgreement(try await request(from: f.cell, requester: f.guest), for: f.guest)
        XCTAssertEqual(state, .signed)

        let g = try await makeFixture(conditions: ["invitationAccepted"])
        _ = try await g.cell.set(keypath: "audience.acceptInvites", value: .list([.string(g.guest.uuid)]), requester: g.owner)
        let invitationState = await g.cell.addAgreement(try await request(from: g.cell, requester: g.guest), for: g.guest)
        XCTAssertEqual(invitationState, .rejected)
    }

    func testOnlyTheOwnerSetsConditionsAndAnotherPersonsProofAdmitsOnlyThatPerson() async throws {
        let f = try await makeFixture(conditions: ["invitationAccepted"])
        do {
            let byGuest = try await f.cell.set(keypath: "audience.admissionConditions", value: .list([]), requester: f.guest)
            XCTAssertEqual(ExploreContract.string(from: byGuest), "denied")
        } catch CellAuthorizationError.denied { }
        let unchanged = try await f.cell.get(keypath: "audience.admissionConditions", requester: f.owner)
        XCTAssertEqual(try names(unchanged), ["invitationAccepted"])

        let payload = ValueType.object(["artifact": .object(f.artifact), "acceptance": .object(f.acceptance)])
        do {
            _ = try await f.cell.set(keypath: "audience.acceptInvitationArtifact", value: payload, requester: f.stranger)
            XCTFail("Third-party acceptance")
        } catch FlowError.denied { }
        let before = await f.cell.addAgreement(try await request(from: f.cell, requester: f.guest), for: f.guest)
        XCTAssertEqual(before, .rejected)
        _ = try await f.cell.set(keypath: "audience.acceptInvitationArtifact", value: payload, requester: f.guest)
        let strangerState = await f.cell.addAgreement(try await request(from: f.cell, requester: f.stranger), for: f.stranger)
        XCTAssertEqual(strangerState, .rejected)
        let guestState = await f.cell.addAgreement(try await request(from: f.cell, requester: f.guest), for: f.guest)
        XCTAssertEqual(guestState, .signed)
    }

    func testRepeatedAcceptancePreservesRegistryMembershipAndPreparedDraft() async throws {
        let f = try await makeFixture(conditions: ["invitationAccepted"])
        let payload = ValueType.object(["artifact": .object(f.artifact), "acceptance": .object(f.acceptance)])
        func deliver() async throws -> Object {
            let reply = try await f.cell.set(keypath: "audience.acceptInvitationArtifact", value: payload, requester: f.guest)
            return try XCTUnwrap(ExploreContract.object(from: reply))
        }
        let first = try await deliver()
        XCTAssertEqual(ExploreContract.bool(from: first["idempotent"]), false)
        XCTAssertNil(first["audience"])
        let prepared = try await f.cell.set(keypath: "crypto.prepareDraftEnvelope", value: .string("behold"), requester: f.owner)
        XCTAssertEqual(ExploreContract.string(from: ExploreContract.object(from: prepared)?["status"]), "prepared")

        typealias Row = [String: Any]
        func snapshot() throws -> Row {
            let data = try JSONEncoder().encode(f.cell)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? Row)
        }
        func row(_ state: Row, _ key: String, _ id: String) throws -> Row {
            let rows = try XCTUnwrap(state[key] as? [String: Row], key)
            return try XCTUnwrap(rows[id], key)
        }
        let before = try snapshot()
        let again = try await deliver()
        XCTAssertEqual(ExploreContract.string(from: again["status"]), "accepted")
        XCTAssertEqual(ExploreContract.bool(from: again["idempotent"]), true)
        let after = try snapshot()
        let invitationID = try XCTUnwrap(ExploreContract.string(from: f.artifact["invitationID"]))
        for (key, id) in [("invitationRecordsByIdentityUUID", f.guest.uuid),
                          ("invitationConsumptionRecordsByInvitationID", invitationID),
                          ("invitationArtifactLedgerByInvitationID", invitationID),
                          ("invitedIdentitiesByUUID", f.guest.uuid),
                          ("preparedEnvelopeDraftsByRequester", f.owner.uuid)] {
            let original = try row(before, key, id)
            let repeated = try row(after, key, id)
            XCTAssertEqual(original.keys.sorted(), repeated.keys.sorted(), key)
            for field in original.keys {
                let options: JSONSerialization.WritingOptions = [.sortedKeys, .fragmentsAllowed]
                let left = try JSONSerialization.data(withJSONObject: XCTUnwrap(original[field]), options: options)
                let right = try JSONSerialization.data(withJSONObject: XCTUnwrap(repeated[field]), options: options)
                XCTAssertEqual(left, right, "\(key).\(field)")
            }
        }
        for key in ["currentMembershipFingerprint", "lastMembershipChangeAt", "lastMembershipChangeReason"] {
            XCTAssertEqual(try XCTUnwrap(before[key] as? String), after[key] as? String, key)
        }
        for key in ["membershipVersion", "currentEnvelopeGeneration"] {
            XCTAssertEqual(try XCTUnwrap(before[key] as? Int), after[key] as? Int, key)
        }
    }

    func testInspectionAndDeliveryRequireLiveInviteeOrOwnerForDetails() async throws {
        let f = try await makeFixture(conditions: ["member"])
        let wrongVault = EphemeralIdentityVault()
        var wrongKey = Identity(f.guest.uuid, displayName: "other", identityVault: wrongVault)
        await wrongVault.addIdentity(identity: &wrongKey, for: "private")
        let delivery = ValueType.object(["artifact": .object(f.artifact), "acceptance": .object(f.acceptance)])
        func inspect(_ requester: Identity, artifact: Object) async throws -> Object {
            let value = try await f.cell.set(keypath: "audience.inspectInvitationArtifact",
                                             value: .object(artifact), requester: requester)
            return try XCTUnwrap(ExploreContract.object(from: value))
        }
        func assertPrivate() async throws {
            for requester in [f.stranger, f.guest.publicIdentitySnapshot(), wrongKey] {
                do {
                    _ = try await inspect(requester, artifact: f.artifact)
                    XCTFail("Inspected another identity's invitation")
                } catch FlowError.denied { }
                do {
                    _ = try await f.cell.set(keypath: "audience.acceptInvitationArtifact",
                                             value: delivery, requester: requester)
                    XCTFail("Accepted another identity's invitation")
                } catch FlowError.denied { }
            }
        }
        _ = try await f.cell.set(keypath: "audience.inviteIdentities",
                                 value: .list([.identity(f.stranger.publicIdentitySnapshot())]), requester: f.owner)
        try await assertPrivate()
        let pending = try await inspect(f.guest, artifact: f.artifact)
        XCTAssertEqual(ExploreContract.string(from: pending["recordStatus"]), "pending")
        _ = try await f.cell.set(keypath: "audience.acceptInvitationArtifact", value: delivery, requester: f.guest)
        for requester in [f.guest, f.owner] {
            let details = try await inspect(requester, artifact: f.artifact)
            XCTAssertEqual(ExploreContract.string(from: details["recordStatus"]), "accepted")
            XCTAssertNotNil(ExploreContract.string(from: details["acceptanceID"]))
            let reply = try await f.cell.set(keypath: "audience.acceptInvitationArtifact",
                                             value: delivery, requester: requester)
            let response = try XCTUnwrap(ExploreContract.object(from: reply))
            XCTAssertEqual(ExploreContract.bool(from: response["idempotent"]), true)
            let own = try XCTUnwrap(ExploreContract.object(from: response["invitation"]))
            XCTAssertEqual(ExploreContract.string(from: own["identityUUID"]), f.guest.uuid)
            XCTAssertEqual(ExploreContract.string(from: own["status"]), "accepted")
            if requester === f.owner {
                let audience = try XCTUnwrap(ExploreContract.object(from: response["audience"]))
                XCTAssertEqual(ExploreContract.list(from: audience["invitations"])?.count, 2)
            } else {
                XCTAssertEqual(response.keys.sorted(), ["acceptanceID", "idempotent", "invitation", "invitationID", "status"])
            }
        }
        var tampered = f.artifact
        tampered["topic"] = .string("tampered")
        do {
            _ = try await inspect(f.guest, artifact: tampered)
            XCTFail("Inspected a tampered invitation")
        } catch FlowError.denied { }
        for (operation, reason) in [("revokeInvites", "revoked"), ("declineInvites", "declined"),
                                    ("generateInvitationArtifacts", "superseded"), ("clearInvites", "not found")] {
            _ = try await f.cell.set(keypath: "audience." + operation, value: .null, requester: f.owner)
            let detail = try await f.cell.set(keypath: "audience.acceptInvitationArtifact",
                                              value: delivery, requester: f.owner)
            XCTAssertTrue(ExploreContract.string(from: detail)?.contains(reason) == true, operation)
            try await assertPrivate()
        }
    }

    func testMemberReturnRequiresNewAgreementAndOwnerProvesSelection() async throws {
        let f = try await makeFixture(conditions: [])
        for requester in [f.guest, f.owner.publicIdentitySnapshot()] {
            do {
                try await f.cell.applyAdmissionConditions([.member], requester: requester)
                XCTFail("Unproven selection")
            } catch AdmissionFactError.ownerProofRequired { }
        }
        try await f.cell.applyAdmissionConditions([.member], requester: f.owner)
        let target = ValueType.list([.string(f.guest.uuid)])
        _ = try await f.cell.set(keypath: "audience.acceptInvites", value: target, requester: f.owner)
        let agreement = try await request(from: f.cell, requester: f.guest)
        let first = await f.cell.addAgreement(agreement, for: f.guest)
        XCTAssertEqual(first, .signed)
        _ = try await f.cell.set(keypath: "audience.revokeInvites", value: target, requester: f.owner)
        _ = try await f.cell.set(keypath: "audience.acceptInvites", value: target, requester: f.owner)
        do {
            _ = try await f.cell.set(keypath: "sendMessage", value: .string("old"), requester: f.guest)
            XCTFail("Old contract revived")
        } catch CellAuthorizationError.denied { }
        let renewed = await f.cell.addAgreement(agreement, for: f.guest)
        XCTAssertEqual(renewed, .signed)
        let sent = try await f.cell.set(keypath: "sendMessage", value: .string("new"), requester: f.guest)
        XCTAssertEqual(ExploreContract.string(from: ExploreContract.object(from: sent)?["status"]), "sent")
    }

    func testAGuestCannotWidenTheAgreementBeyondTheTemplate() async throws {
        let f = try await makeFixture(conditions: ["invitationAccepted"])
        _ = try await f.cell.set(
            keypath: "audience.acceptInvitationArtifact",
            value: .object(["artifact": .object(f.artifact), "acceptance": .object(f.acceptance)]),
            requester: f.guest
        )
        let widened = try await request(from: f.cell, requester: f.guest)
        widened.addGrant("rw--", for: "audience.admissionConditions")
        let widenedState = await f.cell.addAgreement(widened, for: f.guest)
        XCTAssertEqual(widenedState, .rejected)
        let dropped = try await request(from: f.cell, requester: f.guest)
        dropped.conditions = []
        let droppedState = await f.cell.addAgreement(dropped, for: f.guest)
        XCTAssertEqual(droppedState, .rejected)
    }

    func testConditionsAndPolicySurviveARestoredChat() async throws {
        let f = try await makeFixture(conditions: ["invitationAccepted"])
        _ = try await f.cell.set(
            keypath: "audience.acceptInvitationArtifact",
            value: .object(["artifact": .object(f.artifact), "acceptance": .object(f.acceptance)]),
            requester: f.guest
        )
        let restored = try JSONDecoder().decode(ChatCell.self, from: JSONEncoder().encode(f.cell))
        let conditions = try await restored.get(keypath: "audience.admissionConditions", requester: f.owner)
        XCTAssertEqual(try names(conditions), ["invitationAccepted"])
        XCTAssertEqual(restored.agreementAdmissionPolicy, .automaticWhenConditionsMet)
        for requester in [f.guest, f.stranger] {
            do {
                _ = try await restored.get(keypath: "audience.admission.invitationAccepted", requester: requester)
                XCTFail("A restored chat disclosed an admission fact")
            } catch FlowError.denied { }
        }
        let accepted = await restored.addAgreement(try await request(from: restored, requester: f.guest), for: f.guest)
        XCTAssertEqual(accepted, .signed)
        let rejected = await restored.addAgreement(try await request(from: restored, requester: f.stranger), for: f.stranger)
        XCTAssertEqual(rejected, .rejected)
    }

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

    func testContractSignedByMainBeforeChangeStillAdmitsAfterRestore() async throws {
        let name = "legacy_chat_member_contract_026c8e7.json"
        let url = TestFixtures.fixtureURL(named: name)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return XCTFail("Missing \(url.path). Run LegacyChatContractGeneratorTests on clean 026c8e7 with ADMGC_LEGACY_OUT.")
        }
        let fixture = try JSONDecoder().decode(LegacyFixture.self, from: TestFixtures.loadJSON(named: name))
        XCTAssertEqual(fixture.revision, "026c8e75bb8d86fd48f0e6dcfdb087552bee3f66")
        let owner = try fixture.owner.restore()
        let guest = try fixture.guest.restore()
        CellBase.defaultIdentityVault = owner.identityVault
        let cell = fixture.cell
        let contract = fixture.contract
        // Evaluate inside the historical validity interval, even years later.
        let instant = Date(timeIntervalSince1970: contract.issuedAt + 1)
        cell.authorizationClock = { instant }
        let bound = await cell.bindStoredOwnerToRuntimeIdentity(owner)
        XCTAssertTrue(bound)
        let valid = await contract.verifyAuthorizationBinding(expectedIssuer: owner, expectedSubject: guest,
                                                               expectedDomain: cell.identityDomain, now: instant)
        XCTAssertTrue(valid)
        XCTAssertNil(contract.targetCellUUID)
        XCTAssertEqual(contract.agreement.conditions.count, 1)
        let lookup = try XCTUnwrap(contract.agreement.conditions.first as? LookupCondition)
        XCTAssertEqual(lookup.keypath, "target.audience.admission.member")
        guard case .bool(true) = lookup.expectedValue else { return XCTFail("Wrong member condition") }
        let initial = await cell.currentAuthorizationSnapshot()
        XCTAssertEqual(initial.contracts.map(\.uuid), [contract.uuid])
        XCTAssertEqual(initial.contracts.first?.signature, contract.signature)
        let sent = try await cell.set(keypath: "sendMessage", value: .string("legacy"), requester: guest)
        XCTAssertEqual(ExploreContract.string(from: ExploreContract.object(from: sent)?["status"]), "sent")
        do {
            _ = try await cell.set(keypath: "audience.revokeInvites", value: .null, requester: guest)
            XCTFail("A signed legacy administration grant must not override the owner check")
        } catch CellAuthorizationError.denied { }
        _ = try await cell.set(keypath: "audience.revokeInvites", value: .list([.string(guest.uuid)]), requester: owner)
        do {
            _ = try await cell.set(keypath: "sendMessage", value: .string("revoked"), requester: guest)
            XCTFail("Restored contract retained write access after membership loss")
        } catch CellAuthorizationError.denied { }
        let finalState = await cell.currentAuthorizationSnapshot()
        XCTAssertTrue(finalState.contracts.isEmpty)
    }

    func testRestoredChatAcceptsSignedLegacyLookupConditions() async throws {
        let f = try await makeFixture(conditions: ["invitationAccepted", "member"])
        _ = try await f.cell.set(
            keypath: "audience.acceptInvitationArtifact",
            value: .object(["artifact": .object(f.artifact), "acceptance": .object(f.acceptance)]),
            requester: f.guest
        )
        // Freeze the pre-migration Chat lookup construction independently of
        // the new registry. Use the original local signing path (no target UUID).
        let legacy = Agreement(owner: f.owner)
        legacy.state = .signed
        legacy.signatories = [f.owner, f.guest]
        legacy.grants = [Grant(keypath: "sendMessage", permission: "rw--")]
        legacy.conditions = [
            LookupCondition(keypath: "target.audience.admission.invitationAccepted", expectedValue: .bool(true)),
            LookupCondition(keypath: "target.audience.admission.member", expectedValue: .bool(true))
        ]
        let contract = try await Contract.signed(agreement: legacy, issuer: f.owner,
                                                 subject: f.guest, domain: f.cell.identityDomain)
        let encoder = JSONEncoder()
        var saved = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(f.cell)) as? [String: Any])
        saved["contracts"] = try JSONSerialization.jsonObject(with: encoder.encode([contract]))
        saved["members"] = try JSONSerialization.jsonObject(with: encoder.encode([f.guest.publicIdentitySnapshot()]))
        let restored = try JSONDecoder().decode(ChatCell.self, from: JSONSerialization.data(withJSONObject: saved))
        let sent = try await restored.set(keypath: "sendMessage", value: .string("hei"), requester: f.guest)
        guard case let .object(message)? = sent else { return XCTFail("Legacy agreement lost access") }
        XCTAssertEqual(ExploreContract.string(from: message["status"]), "sent")
        let snapshot = await restored.currentAuthorizationSnapshot()
        XCTAssertEqual(snapshot.contracts.map(\.uuid), [contract.uuid])
        do {
            _ = try await restored.get(keypath: "audience.admission.member", requester: f.guest)
            XCTFail("A signed member read a private fact")
        } catch FlowError.denied { }
    }

    func testConditionsTravelInTheAgreementWireFormat() async throws {
        let f = try await makeFixture(conditions: ["invitationAccepted", "member"])
        let agreement = try await request(from: f.cell, requester: f.guest)
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(agreement)) as? [String: Any]
        let conditions = json?["conditions"] as? [[String: Any]]
        XCTAssertEqual(conditions?.count, 2)
        XCTAssertEqual(conditions?.first?["type"] as? String, "lookup")
        let inner = conditions?.first?["condition"] as? [String: Any]
        XCTAssertEqual(inner?["keypath"] as? String, "target.audience.admission.invitationAccepted")
        print("AGREEMENT_WIRE", String(data: try JSONEncoder().encode(agreement), encoding: .utf8)!)
    }
}
