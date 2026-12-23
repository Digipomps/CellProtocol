// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
@_spi(HAVENRuntime) @testable import CellBase

final class GroupInvitationWireTests: XCTestCase {
    private final class Agenda: GeneralCell {
        private var text = "opening"

        required init(owner: Identity) async {
            await super.init(owner: owner)
            agreementTemplate.conditions = [GeneralCell.groupInvitationCondition, Self.conferenceCondition()]
            agreementTemplate.grants = [Grant(keypath: "agenda", permission: "rw--"),
                                        Grant(keypath: "feed", permission: "r---")]
            agreementAdmissionPolicy = .automaticWhenConditionsMet
        }

        required init(from decoder: Decoder) throws { try super.init(from: decoder) }

        override func installCellRuntimeBindingsForAccess() async throws {
            try await enableGroupInvitations()
            let string = ExploreContract.schema(type: "string")
            await registerGet(key: "agenda", owner: storedOwnerIdentity, returns: string) { [weak self] _ in
                .string(self?.text ?? "")
            }
            await registerSet(key: "agenda", owner: storedOwnerIdentity, input: string, returns: string) { [weak self] _, value in
                guard let self, case let .string(text) = value else { throw FlowError.denied }
                self.text = text
                return value
            }
        }

        static func conferenceCondition() -> ProvedClaimCondition {
            ProvedClaimCondition(name: "conference-attendance",
                statement: "identity.claims.ticket = \"oslo-2026\"",
                requiredCredentialType: "ConferenceTicket", subjectClaimPath: "conference")
        }
    }

    private func identity(_ label: String, uuid: String = UUID().uuidString) async -> Identity {
        let vault = EphemeralIdentityVault()
        var identity = Identity(uuid, displayName: label, identityVault: vault)
        await vault.addIdentity(identity: &identity, for: "private")
        return identity
    }

    private func installConferenceTrust(_ resolver: MockCellResolver, reader: Identity, issuer: Identity) async throws {
        let admin = await identity("registry")
        let trusted = await TrustedIssuerCell(owner: admin)
        try await resolver.registerNamedEmitCell(name: "TrustedIssuers", emitCell: trusted,
                                                scope: .scaffoldUnique, identity: reader)
        let context = Agenda.conferenceCondition().name
        _ = try await trusted.set(keypath: "trustedIssuers.policy.upsert", value: .object([
            "contextId": .string(context),
            "threshold": .float(0.5),
            "maximumCredentialAgeSeconds": .float(86_400),
            "requireRevocationCheck": .bool(true),
            "requireSubjectBinding": .bool(true),
            "requireIndependentSources": .integer(0),
            "acceptedDidMethods": .list([.string("did:key")]),
            "claimSchema": .object([
                "credentialType": .string("ConferenceTicket"),
                "subjectPath": .string("credentialSubject.conference"),
                "operator": .string("=="),
                "expectedValue": .string("oslo-2026")
            ])
        ]), requester: admin)
        _ = try await trusted.set(keypath: "trustedIssuers.issuer.upsert", value: .object([
            "issuerId": .string(try issuer.did()),
            "displayName": .string("Conference organizer"),
            "issuerKind": .string("institution"),
            "baseWeight": .float(0.9),
            "contexts": .list([.string(context)])
        ]), requester: admin)
    }

    private func mirrorStatus(of issuer: Identity, sequence: Int, revoked: [String]) async throws {
        var list = OrganizationRoleStatusList(organizationAnchorID: issuer.uuid, issuerDID: try issuer.did(),
            sequence: sequence, issuedAt: IdentityLinkProtocolService.iso8601(Date()), revokedCredentialIDs: revoked)
        list.signature = try await SoftwareOrganizationKeyCustodian(identity: issuer).sign(list.canonicalPayloadData())
        try await CredentialStatusRegistry.shared.accept(list)
    }

    func testAgendaRequiresBothInvitationAndConferenceTicketUntilRemoval() async throws {
        let previousVault = CellBase.defaultIdentityVault
        CellBase.defaultIdentityVault = EphemeralIdentityVault()
        defer { CellBase.defaultIdentityVault = previousVault }
        let previous = CellBase.defaultCellResolver
        let resolver = MockCellResolver()
        CellBase.defaultCellResolver = resolver
        defer { CellBase.defaultCellResolver = previous }
        addTeardownBlock { await CredentialStatusRegistry.shared.clear() }
        let owner = await identity("owner")
        let guest = await identity("attendee")
        let issuer = await identity("organizer")
        let agenda = await Agenda(owner: owner)
        let anchor = TestEmitCell(owner: guest, uuid: UUID().uuidString)
        try await resolver.registerNamedEmitCell(name: "EntityAnchor", emitCell: anchor,
                                                scope: .identityUnique, identity: guest)
        try await installConferenceTrust(resolver, reader: guest, issuer: issuer)
        try await mirrorStatus(of: issuer, sequence: 1, revoked: [])

        func refused(_ reason: String) async throws {
            let template = try agenda.agreementTemplate.publicDescriptorSnapshot()
            let result = await agenda.addAgreement(template, for: guest)
            XCTAssertEqual(result, .rejected, reason)
            do {
                _ = try await agenda.get(keypath: "agenda", requester: guest)
                XCTFail(reason)
            } catch CellAuthorizationError.denied { }
        }

        let invitation = try await agenda.invite(guest, expiresAt: nil, requester: owner)
        try await refused("invitation only")
        try await agenda.revokeInvitation(id: invitation.id, requester: owner)
        var ticket = try await VCClaim(type: "ConferenceTicket", issuerIdentity: issuer, subjectIdentity: guest,
                                       credentialSubject: ["conference": .string("oslo-2026")])
        try await ticket.generateProof(issuerIdentity: issuer)
        let verified = try await ticket.verify()
        XCTAssertTrue(verified)
        _ = try await anchor.set(keypath: "claims.ticket", value: .verifiableCredential(ticket), requester: guest)
        try await refused("ticket only")
        try await agenda.invite(guest, expiresAt: nil, requester: owner)
        let source = await GeneralCell(owner: guest)
        let result = try await source.attach(emitter: agenda, label: "agenda", requester: guest)
        XCTAssertEqual(result, .connected)
        _ = try await agenda.set(keypath: "agenda", value: .string("discussion"), requester: guest)
        let read = try await agenda.get(keypath: "agenda", requester: guest)
        XCTAssertEqual(ExploreContract.string(from: read), "discussion")
        try await agenda.removeMember(uuid: guest.uuid, signingKeyFingerprint: nil, requester: owner)
        try await refused("removed, still holding ticket")
        let retained = try await agenda.get(keypath: "agenda", requester: owner)
        XCTAssertEqual(ExploreContract.string(from: retained), "discussion")
    }

    func testEveryInvitationVectorDeclaresTimeEncoding() throws {
        typealias Row = [String: Any]
        let data = TestFixtures.loadJSON(named: "group_invitation_v1.json")
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? Row)
        let cases = try XCTUnwrap(root["cases"] as? [Row])
        XCTAssertEqual(cases.count, 9)
        let reference = "seconds since 2001-01-01T00:00:00Z"
        for vector in cases {
            let name = try XCTUnwrap(vector["name"] as? String)
            let fields = try XCTUnwrap(vector["timeEncoding"] as? [String: String], name)
            XCTAssertEqual(fields["now"], reference, name)
            XCTAssertEqual(fields["group.invite.expiresAt"], "ISO 8601 with timezone, no fractional seconds", name)
            if vector["admissionAt"] != nil {
                XCTAssertEqual(fields["admissionAt"], reference, name)
                XCTAssertEqual(fields["groupInvitations.revokedKeys.*.*"], "seconds since 1970-01-01T00:00:00Z", name)
            }
            if name != "removed" {
                let expiry = name == "reinvited" ? "groupInvitations.invitations[].expiresAt" : "invitation.expiresAt"
                XCTAssertEqual(fields[expiry], reference, name)
            }
        }
    }

    func testGroupInvitationWireV1DecodingAndAdmission() async throws {
        typealias Row = [String: Any]
        func json(_ value: Any) throws -> Data {
            try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
        }
        let data = TestFixtures.loadJSON(named: "group_invitation_v1.json")
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? Row)
        XCTAssertEqual(root["version"] as? Int, 1)
        let cellID = try XCTUnwrap(root["cellUUID"] as? String)
        let subjectID = try XCTUnwrap(root["subjectUUID"] as? String)
        let fingerprint = try XCTUnwrap(root["signingKeyFingerprint"] as? String)
        let now = Date(timeIntervalSinceReferenceDate: try XCTUnwrap(root["now"] as? Double))
        let condition = try json(XCTUnwrap(root["condition"]))
        let typed = try JSONDecoder().decode(TypedCondition.self, from: condition)
        let lookup = try XCTUnwrap(typed.condition as? LookupCondition)
        var expected = GeneralCell.groupInvitationCondition
        expected.uuid = lookup.uuid
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        XCTAssertEqual(try encoder.encode(TypedCondition(type: .lookup, condition: expected)), condition)
        let owner = await identity("owner")
        let guest = await identity("subject", uuid: subjectID)
        let liveKey = try XCTUnwrap(guest.signingPublicKeyFingerprint)
        let fixture = await Agenda(owner: owner)
        fixture.uuid = cellID
        fixture.agreementTemplate.conditions = [lookup]
        let snapshot = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(fixture)) as? Row)
        let cases = try XCTUnwrap(root["cases"] as? [Row])
        XCTAssertEqual(cases.compactMap { $0["name"] as? String },
                       ["valid", "wrongCell", "wrongKey", "expired", "atDeadline", "unknownField", "missingField",
                        "removed", "reinvited"])
        var original: Contract?
        for vector in cases {
            let name = try XCTUnwrap(vector["name"] as? String)
            let decodes = try XCTUnwrap(vector["decodes"] as? Bool)
            let admits = try XCTUnwrap(vector["admits"] as? Bool)
            if name == "removed" || name == "reinvited" {
                let instant = Date(timeIntervalSinceReferenceDate: try XCTUnwrap(vector["admissionAt"] as? Double))
                let raw = try json(XCTUnwrap(vector["groupInvitations"]))
                var group = try JSONDecoder().decode(GeneralAuditor.GroupState.self, from: raw)
                XCTAssertTrue(decodes)
                XCTAssertEqual(try encoder.encode(group), raw)
                let cutoff = try XCTUnwrap(group.revokedKeys[subjectID]?[fingerprint])
                XCTAssertEqual(cutoff, now.timeIntervalSince1970 + GeneralCell.externalAdmissionClockTolerance)
                XCTAssertGreaterThan(instant.timeIntervalSince1970, cutoff)
                XCTAssertEqual(group.invitations.count, admits ? 1 : 0)
                let firstEntry = try XCTUnwrap(cases.first?["invitation"] as? Row)
                let originalID = try XCTUnwrap(firstEntry["id"] as? String)
                group.revokedKeys[subjectID] = [liveKey: cutoff]
                group.invitations = group.invitations.map { invitation in
                    XCTAssertTrue(invitation.matches(cell: cellID, uuid: subjectID, fingerprint: fingerprint))
                    XCTAssertTrue(invitation.permitsAdmission(at: instant))
                    XCTAssertNotEqual(invitation.id, originalID)
                    return GroupInvitation(id: invitation.id, cellUUID: cellID, subjectUUID: subjectID,
                                           signingKeyFingerprint: liveKey, expiresAt: invitation.expiresAt)
                }
                // Restore the original signed bytes alongside the later decision.
                // Reinvitation must allow a new signature, never replay of the old one.
                let old = try XCTUnwrap(original)
                var image = snapshot
                image["contracts"] = try JSONSerialization.jsonObject(with: encoder.encode([old]))
                image["groupInvitations"] = try JSONSerialization.jsonObject(with: encoder.encode(group))
                let restored = try JSONDecoder().decode(Agenda.self, from: json(image))
                restored.authorizationClock = { instant }
                let bound = await restored.bindStoredOwnerToRuntimeIdentity(owner)
                XCTAssertTrue(bound, name)
                let stale = await restored.currentAuthorizationSnapshot()
                XCTAssertTrue(stale.members.isEmpty, name)
                let replay = await restored.acceptExternallySignedAgreement(old, for: guest)
                XCTAssertEqual(replay, .rejected, name)
                let client = await GeneralCell(owner: guest)
                let result = try await client.attach(emitter: restored, label: "room", requester: guest)
                XCTAssertEqual(result, admits ? .connected : .signContract, name)
                let after = await restored.currentAuthorizationSnapshot()
                XCTAssertEqual(after.members.count, admits ? 1 : 0, name)
                if admits {
                    let fresh = try XCTUnwrap(after.contracts.first { $0.uuid != old.uuid })
                    XCTAssertGreaterThan(fresh.issuedAt, cutoff)
                }
                continue
            }
            var entry = try XCTUnwrap(vector["invitation"] as? Row)
            let raw = try json(entry)
            if !decodes {
                XCTAssertThrowsError(try JSONDecoder().decode(GroupInvitation.self, from: raw), name)
                var invalid = snapshot
                invalid["groupInvitations"] = ["invitations": [entry], "revokedKeys": Row()] as Row
                XCTAssertThrowsError(try JSONDecoder().decode(Agenda.self, from: json(invalid)), name)
                XCTAssertFalse(admits, name)
                continue
            }
            let invitation = try JSONDecoder().decode(GroupInvitation.self, from: raw)
            XCTAssertEqual(try encoder.encode(invitation), raw, name)
            XCTAssertEqual(invitation.matches(cell: cellID, uuid: subjectID, fingerprint: fingerprint)
                           && invitation.permitsAdmission(at: now), admits, name)

            // Substitute only the fixture's known-good key for the ephemeral
            // signer. Preserve the wrong key, target and exact deadline.
            if invitation.signingKeyFingerprint == fingerprint { entry["signingKeyFingerprint"] = liveKey }
            var image = snapshot
            image["groupInvitations"] = ["invitations": [entry], "revokedKeys": Row()] as Row
            let restored = try JSONDecoder().decode(Agenda.self, from: json(image))
            restored.authorizationClock = { now }
            let bound = await restored.bindStoredOwnerToRuntimeIdentity(owner)
            XCTAssertTrue(bound, name)
            let client = await GeneralCell(owner: guest)
            let result = try await client.attach(emitter: restored, label: "room", requester: guest)
            XCTAssertEqual(result, admits ? .connected : .signContract, name)
            let installed = await restored.currentAuthorizationSnapshot()
            XCTAssertEqual(installed.contracts.count, admits ? 1 : 0, name)
            if name == "valid" { original = try XCTUnwrap(installed.contracts.first) }
        }
    }
}
