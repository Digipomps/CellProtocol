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

final class ChatGroupMigrationTests: XCTestCase {
    private func person(_ label: String, uuid: String = UUID().uuidString) async -> Identity {
        let vault = EphemeralIdentityVault()
        var person = Identity(uuid, displayName: label, identityVault: vault)
        await vault.addIdentity(identity: &person, for: "private")
        return person
    }

    private func attach(_ chat: ChatCell, _ guest: Identity, _ expected: ConnectState) async throws {
        let client = await GeneralCell(owner: guest)
        let result = try await client.attach(emitter: chat, label: "chat", requester: guest)
        XCTAssertEqual(result, expected)
    }

    private func invite(_ guest: Identity, to chat: ChatCell, by owner: Identity) async throws {
        _ = try await chat.set(keypath: "audience.inviteIdentities",
                               value: .list([.identity(guest.publicIdentitySnapshot())]), requester: owner)
    }

    private func denied(_ operation: () async throws -> Void) async throws {
        do {
            try await operation()
            XCTFail("Unexpected access")
        } catch FlowError.denied { }
        catch CellAuthorizationError.denied { }
        catch AdmissionFactError.ownerProofRequired { }
    }

    func testDefaultChatUsesOnlyInvitedKeyAndOwnerKeepsAccessAfterRemoval() async throws {
        let owner = await person("owner")
        let guest = await person("guest")
        let other = await person("other", uuid: guest.uuid)
        let chat = await ChatCell(owner: owner)
        let paths = chat.agreementTemplate.conditions.compactMap { ($0 as? LookupCondition)?.keypath }
        XCTAssertEqual(paths, ["target.group.admission.invited"])
        try await invite(guest, to: chat, by: owner)
        try await denied { _ = try await chat.get(keypath: "messages", requester: guest) }
        try await attach(chat, other, .signContract)
        try await attach(chat, guest, .connected)
        try await denied { _ = try await chat.set(keypath: "sendMessage", value: .string("x"), requester: other) }
        _ = try await chat.set(keypath: "sendMessage", value: .string("first"), requester: guest)
        let restored = try JSONDecoder().decode(ChatCell.self, from: JSONEncoder().encode(chat))
        let rebound = await restored.bindStoredOwnerToRuntimeIdentity(owner)
        XCTAssertTrue(rebound)
        let messages = try await restored.get(keypath: "messages", requester: guest)
        XCTAssertEqual(ExploreContract.list(from: messages)?.count, 1)
        _ = try await restored.set(keypath: "audience.removeContextMembers",
                                   value: .list([.string(guest.uuid)]), requester: owner)
        try await attach(restored, guest, .signContract)
        try await denied { _ = try await restored.get(keypath: "messages", requester: guest) }
        _ = try await restored.set(keypath: "sendMessage", value: .string("second"), requester: owner)
        let retained = try await restored.get(keypath: "messages", requester: owner)
        XCTAssertEqual(ExploreContract.list(from: retained)?.count, 2)
    }

    func testArtifactDeadlineClosesFirstAdmissionButKeepsExistingChatMember() async throws {
        let owner = await person("owner")
        let early = await person("early")
        let late = await person("late")
        let chat = await ChatCell(owner: owner)
        for guest in [early, late] { try await invite(guest, to: chat, by: owner) }
        let issued = try await chat.set(keypath: "audience.generateInvitationArtifacts", value: .bool(true), requester: owner)
        let artifacts = try XCTUnwrap(ExploreContract.list(from: issued))
        XCTAssertEqual(artifacts.count, 2)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let timestamp = try XCTUnwrap(ExploreContract.string(from: ExploreContract.object(from: artifacts.first)?["expiresAt"]))
        let deadline = try XCTUnwrap(formatter.date(from: timestamp))
        XCTAssertEqual(chat.localGroupInvitations.count, 2)
        for invitation in chat.localGroupInvitations { XCTAssertEqual(invitation.expiresAt, deadline) }
        chat.authorizationClock = { deadline.addingTimeInterval(-1) }
        try await attach(chat, early, .connected)
        let restored = try JSONDecoder().decode(ChatCell.self, from: JSONEncoder().encode(chat))
        restored.authorizationClock = { deadline }
        let bound = await restored.bindStoredOwnerToRuntimeIdentity(owner)
        XCTAssertTrue(bound)
        try await attach(restored, late, .signContract)
        try await denied { _ = try await restored.get(keypath: "messages", requester: late) }
        _ = try await restored.set(keypath: "sendMessage", value: .string("after expiry"), requester: early)
        let result = try await restored.get(keypath: "messages", requester: owner)
        XCTAssertEqual(ExploreContract.list(from: result)?.count, 1)
    }

    func testChatInvitationForSecondKeyPreservesFirstContractUntilExplicitRemoval() async throws {
        let owner = await person("owner")
        let first = await person("first")
        let second = await person("second", uuid: first.uuid)
        let chat = await ChatCell(owner: owner)
        try await invite(first, to: chat, by: owner)
        try await attach(chat, first, .connected)
        let initial = await chat.currentAuthorizationSnapshot()
        let original = try XCTUnwrap(initial.contracts.first)
        try await invite(second, to: chat, by: owner)
        _ = try await chat.get(keypath: "messages", requester: first)
        try await attach(chat, second, .connected)
        let both = await chat.currentAuthorizationSnapshot()
        XCTAssertEqual(both.members.count, 2)
        XCTAssertTrue(both.contracts.contains { $0.uuid == original.uuid })
        try await chat.removeMember(uuid: first.uuid, signingKeyFingerprint: try XCTUnwrap(first.signingPublicKeyFingerprint),
                                    requester: owner)
        try await denied { _ = try await chat.get(keypath: "messages", requester: first) }
        _ = try await chat.get(keypath: "messages", requester: second)
    }

    func testMemberCannotReadRegisterOrAdministerAnotherMember() async throws {
        let (chat, owner, member) = try await localChat()
        let peer = await person("peer")
        let next = await person("next")
        try await invite(peer, to: chat, by: owner)
        try await attach(chat, peer, .connected)
        let target = ValueType.list([.string(peer.uuid)])
        _ = try await chat.set(keypath: "audience.mode", value: .string("invitedIdentities"), requester: owner)
        let pending = try await chat.get(keypath: "crypto.state", requester: member)
        _ = try await chat.set(keypath: "audience.acceptInvites", value: target, requester: owner)
        // The owner's delivery view still tracks acceptance. Both established
        // members must see both peers irrespective of that delivery status.
        let visible = try await chat.get(keypath: "audience.inheritedRecipients", requester: member)
        let visibleRows = try XCTUnwrap(ExploreContract.list(from: visible))
        let visibleIDs = visibleRows.compactMap { ExploreContract.string(from: ExploreContract.object(from: $0)?["identityUUID"]) }
        XCTAssertEqual(visibleIDs.sorted(), [owner.uuid, member.uuid, peer.uuid].sorted())
        let prepared = try await chat.set(keypath: "crypto.prepareDraftEnvelope", value: .string("both"), requester: member)
        let draft = try XCTUnwrap(ExploreContract.object(from: prepared))
        XCTAssertEqual(draft["recipientCount"], .integer(3))
        let rows = try XCTUnwrap(ExploreContract.list(from: draft["recipients"]))
        let draftIDs = rows.compactMap { ExploreContract.string(from: ExploreContract.object(from: $0)?["identityUUID"]) }
        XCTAssertEqual(draftIDs.sorted(), visibleIDs.sorted())
        let ownerState = try await chat.get(keypath: "state", requester: owner)
        let ownerCrypto = try XCTUnwrap(ExploreContract.object(from: ExploreContract.object(from: ownerState)?["crypto"]))
        XCTAssertEqual(ownerCrypto["recipientCount"], .integer(2))
        XCTAssertEqual(ownerCrypto["lastMembershipChangeReason"], .string("invitationStatusChanged:accepted"))
        let membership = try XCTUnwrap(ExploreContract.object(from: ownerCrypto["membership"]))
        let ids = try XCTUnwrap(ExploreContract.list(from: membership["recipientIdentityUUIDs"]))
        XCTAssertTrue(ids.contains(.string(peer.uuid)))
        // The administration snapshot tracks delivery. The envelope follows admission.
        let ownerDraft = try await chat.set(keypath: "crypto.prepareDraftEnvelope", value: .string("both"), requester: owner)
        try assertEnvelopeRecipients(ownerDraft, [owner, member, peer])
        for path in ["crypto.membership", "crypto.recipients", "crypto.rekeyStatus"] {
            try await denied { _ = try await chat.get(keypath: path, requester: member) }
            _ = try await chat.get(keypath: path, requester: owner)
        }
        try await denied { _ = try await chat.set(keypath: "crypto.requestRekey", value: .null, requester: member) }
        for path in ["invitations", "invitationLedger", "invitationArtifacts", "invitedRecipients", "resolvedRecipients"] {
            try await denied { _ = try await chat.get(keypath: "audience." + path, requester: member) }
        }
        for path in ["acceptInvites", "declineInvites", "revokeInvites", "removeContextMembers",
                     "clearInvites", "generateInvitationArtifacts"] {
            for payload in [target, .null] {
                try await denied { _ = try await chat.set(keypath: "audience." + path, value: payload, requester: member) }
            }
        }
        try await denied { try await self.invite(next, to: chat, by: member) }
        try await denied { try await self.invite(next, to: chat, by: owner.publicIdentitySnapshot()) }
        try await denied {
            _ = try await chat.set(keypath: "removeMember." + peer.uuid, value: .bool(true), requester: member)
        }
        await chat.removeMember(uuid: peer.uuid, requester: member)
        let state = try await chat.get(keypath: "state", requester: member)
        let audience = try await chat.get(keypath: "audience", requester: member)
        let nested = try XCTUnwrap(ExploreContract.object(from: state)?["audience"])
        let crypto = try XCTUnwrap(ExploreContract.object(from: state)?["crypto"])
        let summary = try XCTUnwrap(ExploreContract.object(from: crypto))
        XCTAssertNotNil(summary["policy"])
        for field in ["membership", "rekeyStatus", "recipientCount", "recipientIdentityUUIDs",
                      "lastMembershipChangeReason", "lastMembershipChangeAt", "membershipVersion", "rekeySummary"] {
            XCTAssertNil(summary[field], field)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let baseline = try encoder.encode(pending)
        XCTAssertEqual(try encoder.encode(crypto), baseline)
        for path in ["crypto", "crypto.state"] {
            let direct = try await chat.get(keypath: path, requester: member)
            XCTAssertEqual(try encoder.encode(direct), baseline)
        }
        for value in [audience, nested] {
            let summary = try XCTUnwrap(ExploreContract.object(from: value))
            XCTAssertNil(summary["invitations"])
            XCTAssertNil(summary["invitationLedgerCount"])
            XCTAssertNil(summary["invitedRecipients"])
        }
        let records = try await chat.get(keypath: "audience.invitations", requester: owner)
        XCTAssertEqual(ExploreContract.list(from: records)?.count, 2)
        try await attach(chat, next, .signContract)
        _ = try await chat.set(keypath: "sendMessage", value: .string("still here"), requester: peer)
    }

    func testMemberCanPrepareEnvelopeWithoutReadingInvitationRoster() async throws {
        let (chat, owner, member) = try await localChat()
        let accepted = await person("accepted")
        let pending = await person("pending")
        for invitee in [accepted, pending] { try await invite(invitee, to: chat, by: owner) }
        _ = try await chat.set(keypath: "audience.acceptInvites", value: .list([.string(accepted.uuid)]), requester: owner)
        try await denied { _ = try await chat.get(keypath: "crypto.recipients", requester: member) }
        let prepared = try await chat.set(keypath: "crypto.prepareDraftEnvelope", value: .string("hello"), requester: member)
        let draft = try XCTUnwrap(ExploreContract.object(from: prepared))
        XCTAssertEqual(draft["status"], .string("prepared"))
        let recipients = try XCTUnwrap(ExploreContract.list(from: draft["recipients"]))
        let ids = recipients.compactMap { ExploreContract.string(from: ExploreContract.object(from: $0)?["identityUUID"]) }
        XCTAssertFalse(ids.contains(accepted.uuid))
        XCTAssertEqual(draft["recipientCount"], .integer(2))
        XCTAssertEqual(ids.sorted(), [owner.uuid, member.uuid].sorted())
        let header = try XCTUnwrap(ExploreContract.object(from: draft["header"]))
        let wrapped = try XCTUnwrap(ExploreContract.list(from: header["recipientKeys"]))
        let wrappedIDs = wrapped.compactMap { ExploreContract.string(from: ExploreContract.object(from: $0)?["recipientIdentityUUID"]) }
        XCTAssertEqual(wrappedIDs.sorted(), ids.sorted())
        var probe = draft
        probe["recipientIdentityUUID"] = .string(accepted.uuid)
        let unknown = try await chat.set(keypath: "crypto.openEnvelope", value: .object(probe), requester: member)
        XCTAssertEqual(unknown, .string("error: unknown recipient identity"))
        XCTAssertFalse(ids.contains(pending.uuid))
        XCTAssertNil(draft["lastMembershipChangeReason"])
    }

    private func localChat() async throws -> (ChatCell, Identity, Identity) {
        // The preview provider needs the sender's key in its vault.
        let vault = EphemeralIdentityVault(randomUUIDs: true)
        let first = await vault.identity(for: "owner", makeNewIfNotFound: true)
        let second = await vault.identity(for: "sender", makeNewIfNotFound: true)
        let owner = try XCTUnwrap(first)
        let member = try XCTUnwrap(second)
        let chat = await ChatCell(owner: owner)
        try await chat.invite(member, expiresAt: nil, requester: owner)
        try await attach(chat, member, .connected)
        return (chat, owner, member)
    }

    func testMemberDraftIncludesBothEnrolledKeysWithoutAcceptance() async throws {
        let (chat, owner, member) = try await localChat()
        let first = await person("first")
        let second = await person("second", uuid: first.uuid)
        for key in [first, second] {
            try await invite(key, to: chat, by: owner)
            try await attach(chat, key, .connected)
        }
        _ = try await chat.set(keypath: "audience.mode", value: .string("invitedIdentities"), requester: owner)
        let prepared = try await chat.set(keypath: "crypto.prepareDraftEnvelope", value: .string("all"), requester: member)
        let draft = try XCTUnwrap(ExploreContract.object(from: prepared))
        XCTAssertEqual(draft["recipientCount"], .integer(4))
        let rows = try XCTUnwrap(ExploreContract.list(from: draft["recipients"]))
        let keys = rows.compactMap { ExploreContract.string(from: ExploreContract.object(from: $0)?["publicKeyBase64"]) }
        let expected = try [owner, member, first, second].map {
            try XCTUnwrap($0.publicKeyAgreementSecureKey?.compressedKey).base64EncodedString()
        }
        XCTAssertEqual(keys.sorted(), expected.sorted())
        let header = try XCTUnwrap(ExploreContract.object(from: draft["header"]))
        let wrapped = try XCTUnwrap(ExploreContract.list(from: header["recipientKeys"]))
        XCTAssertEqual(wrapped.count, 4)
        XCTAssertEqual(wrapped.filter { ExploreContract.object(from: $0)?["recipientIdentityUUID"] == .string(first.uuid) }.count, 2)
    }

    func testExpiredParticipantLeavesMemberDraftAndAudience() async throws {
        let (chat, owner, member) = try await localChat()
        let peer = await person("short lived")
        let now = Date()
        chat.authorizationClock = { now }
        try await chat.invite(peer, expiresAt: nil, requester: owner)
        let short = try chat.agreementTemplate.publicDescriptorSnapshot()
        short.duration = 60
        let signed = await chat.addAgreement(short, for: peer)
        XCTAssertEqual(signed, .signed)
        _ = try await chat.get(keypath: "messages", requester: peer)
        let before = try await chat.set(keypath: "crypto.prepareDraftEnvelope", value: .string("before"), requester: member)
        XCTAssertEqual(ExploreContract.object(from: before)?["recipientCount"], .integer(3))
        chat.authorizationClock = { now.addingTimeInterval(61) }
        let cached = try await chat.get(keypath: "crypto.draftEnvelope", requester: member)
        XCTAssertEqual(cached, .null)
        let after = try await chat.set(keypath: "crypto.prepareDraftEnvelope", value: .object([
            "body": .string("after"), "recipientIDs": .list([.string(peer.uuid)])
        ]), requester: member)
        XCTAssertEqual(ExploreContract.object(from: after)?["recipientCount"], .integer(2))
        let audience = try await chat.get(keypath: "audience", requester: member)
        let direct = try await chat.get(keypath: "audience.inheritedRecipients", requester: member)
        for value: ValueType? in [after, ExploreContract.object(from: audience)?["inheritedRecipients"], direct] {
            let data = try JSONEncoder().encode(XCTUnwrap(value))
            XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(peer.uuid))
        }
    }

    private func assertEnvelopeRecipients(_ value: ValueType?, _ expected: [Identity]) throws {
        let envelope = try XCTUnwrap(ExploreContract.object(from: value))
        XCTAssertEqual(envelope["recipientCount"], .integer(expected.count))
        let rows = try XCTUnwrap(ExploreContract.list(from: envelope["recipients"]))
        XCTAssertEqual(rows.count, expected.count)
        let header = try XCTUnwrap(ExploreContract.object(from: envelope["header"]))
        let wrapped = try XCTUnwrap(ExploreContract.list(from: header["recipientKeys"]))
        XCTAssertEqual(wrapped.count, expected.count)
        let wrappedIDs = wrapped.compactMap { ExploreContract.string(from: ExploreContract.object(from: $0)?["recipientIdentityUUID"]) }
        XCTAssertEqual(wrappedIDs.sorted(), expected.map(\.uuid).sorted())
        for identity in expected {
            let key = try XCTUnwrap(identity.publicKeyAgreementSecureKey?.compressedKey)
            XCTAssertTrue(rows.contains { row in
                let descriptor = ExploreContract.object(from: row)
                return descriptor?["identityUUID"] == .string(identity.uuid) &&
                    descriptor?["publicKeyBase64"] == .string(key.base64EncodedString())
            })
        }
    }

    func testOwnerBroadcastArchiveExcludesAcceptedAndPendingInvitees() async throws {
        let (chat, owner, member) = try await localChat()
        let accepted = await person("accepted only")
        let pending = await person("pending only")
        for guest in [accepted, pending] { try await invite(guest, to: chat, by: owner) }
        _ = try await chat.set(keypath: "audience.acceptInvites", value: .list([.string(accepted.uuid)]), requester: owner)
        let register = try await chat.get(keypath: "audience.invitations", requester: owner)
        let rows = try XCTUnwrap(ExploreContract.list(from: register))
        XCTAssertTrue(rows.contains { row in
            let receipt = ExploreContract.object(from: row)
            return receipt?["identityUUID"] == .string(accepted.uuid) && receipt?["status"] == .string("accepted")
        })
        _ = try await chat.get(keypath: "messages", requester: member)
        _ = try await chat.set(keypath: "crypto.persistenceMode", value: .string("draftAndSentArchive"), requester: owner)
        _ = try await chat.set(keypath: "compose.body", value: .string("broadcast"), requester: owner)
        let draft = try await chat.set(keypath: "crypto.prepareDraftEnvelope", value: .bool(true), requester: owner)
        try assertEnvelopeRecipients(draft, [owner, member])
        _ = try await chat.set(keypath: "sendComposedMessage", value: .bool(true), requester: owner)
        let archive = try await chat.get(keypath: "crypto.encryptedMessages", requester: member)
        let messages = try XCTUnwrap(ExploreContract.list(from: archive))
        XCTAssertEqual(messages.count, 1)
        try assertEnvelopeRecipients(messages.first, [owner, member])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let encoded = String(decoding: try encoder.encode(archive), as: UTF8.self)
        for guest in [accepted, pending] {
            XCTAssertFalse(encoded.contains(guest.uuid))
            XCTAssertFalse(encoded.contains(guest.displayName))
            let key = try XCTUnwrap(guest.publicKeyAgreementSecureKey?.compressedKey)
            XCTAssertFalse(encoded.contains(key.base64EncodedString()))
            try await denied { _ = try await chat.get(keypath: "crypto.encryptedMessages", requester: guest) }
        }
    }

    func testOwnerDraftUsesAllEnrolledKeysInEveryAudienceMode() async throws {
        let (chat, owner, member) = try await localChat()
        let first = await person("first")
        let second = await person("second", uuid: first.uuid)
        let accepted = await person("accepted only")
        for key in [first, second] {
            try await invite(key, to: chat, by: owner)
            try await attach(chat, key, .connected)
        }
        try await invite(accepted, to: chat, by: owner)
        _ = try await chat.set(keypath: "audience.acceptInvites", value: .list([.string(accepted.uuid)]), requester: owner)
        for mode in ["contextMembers", "invitedIdentities", "hybrid"] {
            _ = try await chat.set(keypath: "audience.mode", value: .string(mode), requester: owner)
            let all = try await chat.set(keypath: "crypto.prepareDraftEnvelope", value: .string("all"), requester: owner)
            try assertEnvelopeRecipients(all, [owner, member, first, second])
            let selected = try await chat.set(keypath: "crypto.prepareDraftEnvelope", value: .object([
                "body": .string("selected"), "recipientIDs": .list([.string(first.uuid), .string(accepted.uuid)])
            ]), requester: owner)
            try assertEnvelopeRecipients(selected, [owner, first, second])
        }
    }

    func testOwnerDraftRechecksExpiredParticipantBeforeArchiving() async throws {
        let (chat, owner, member) = try await localChat()
        let peer = await person("short lived")
        let now = Date()
        chat.authorizationClock = { now }
        try await chat.invite(peer, expiresAt: nil, requester: owner)
        let short = try chat.agreementTemplate.publicDescriptorSnapshot()
        short.duration = 60
        let signed = await chat.addAgreement(short, for: peer)
        XCTAssertEqual(signed, .signed)
        _ = try await chat.flow(requester: peer)
        _ = try await chat.set(keypath: "crypto.persistenceMode", value: .string("draftAndSentArchive"), requester: owner)
        _ = try await chat.set(keypath: "compose.body", value: .string("expires"), requester: owner)
        let before = try await chat.set(keypath: "crypto.prepareDraftEnvelope", value: .bool(true), requester: owner)
        try assertEnvelopeRecipients(before, [owner, member, peer])
        chat.authorizationClock = { now.addingTimeInterval(61) }
        let cached = try await chat.get(keypath: "crypto.draftEnvelope", requester: owner)
        XCTAssertEqual(cached, .null)
        _ = try await chat.set(keypath: "sendComposedMessage", value: .bool(true), requester: owner)
        let archive = try await chat.get(keypath: "crypto.encryptedMessages", requester: owner)
        XCTAssertEqual(ExploreContract.list(from: archive)?.count, 0)
        let after = try await chat.set(keypath: "crypto.prepareDraftEnvelope", value: .string("after"), requester: owner)
        try assertEnvelopeRecipients(after, [owner, member])
    }

    func testArchiveRequiresOriginalSigningKeyEvenWithSameAgreementKey() async throws {
        let (chat, owner, member) = try await localChat()
        let other = await person("different signer", uuid: member.uuid)
        other.publicKeyAgreementSecureKey = member.publicKeyAgreementSecureKey
        XCTAssertNotEqual(other.signingPublicKeyFingerprint, member.signingPublicKeyFingerprint)
        _ = try await chat.flow(requester: member)
        _ = try await chat.set(keypath: "crypto.persistenceMode", value: .string("draftAndSentArchive"), requester: owner)
        _ = try await chat.set(keypath: "compose.body", value: .string("first signer"), requester: owner)
        let draft = try await chat.set(keypath: "crypto.prepareDraftEnvelope", value: .bool(true), requester: owner)
        try assertEnvelopeRecipients(draft, [owner, member])
        _ = try await chat.set(keypath: "sendComposedMessage", value: .bool(true), requester: owner)
        try await chat.invite(other, expiresAt: nil, requester: owner)
        try await attach(chat, other, .connected)
        let restored = try JSONDecoder().decode(ChatCell.self, from: JSONEncoder().encode(chat))
        let bound = await restored.bindStoredOwnerToRuntimeIdentity(owner)
        XCTAssertTrue(bound)
        let members = await restored.authorizationMembers()
        XCTAssertEqual(members.count, 2)
        for identity in members {
            XCTAssertEqual(identity.publicKeyAgreementSecureKey?.compressedKey, member.publicKeyAgreementSecureKey?.compressedKey)
        }
        let own = try await restored.get(keypath: "crypto.encryptedMessages", requester: member)
        XCTAssertEqual(ExploreContract.list(from: own)?.count, 1)
        let deniedArchive = try await restored.get(keypath: "crypto.encryptedMessages", requester: other)
        XCTAssertEqual(ExploreContract.list(from: deniedArchive)?.count, 0)
    }

    func testLegacyArchiveWithoutSigningFingerprintsRemainsReadableByOwnerOnly() async throws {
        let (chat, owner, member) = try await localChat()
        _ = try await chat.flow(requester: member)
        _ = try await chat.set(keypath: "crypto.persistenceMode", value: .string("draftAndSentArchive"), requester: owner)
        _ = try await chat.set(keypath: "compose.body", value: .string("legacy"), requester: owner)
        _ = try await chat.set(keypath: "crypto.prepareDraftEnvelope", value: .bool(true), requester: owner)
        _ = try await chat.set(keypath: "sendComposedMessage", value: .bool(true), requester: owner)
        typealias Row = [String: Any]
        var saved = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(chat)) as? Row)
        var records = try XCTUnwrap(saved["encryptedMessageRecordsByMessageID"] as? [String: Row])
        let id = try XCTUnwrap(records.keys.first)
        records[id]?.removeValue(forKey: "recipientSigningFingerprints")
        saved["encryptedMessageRecordsByMessageID"] = records
        let restored = try JSONDecoder().decode(ChatCell.self, from: JSONSerialization.data(withJSONObject: saved))
        let bound = await restored.bindStoredOwnerToRuntimeIdentity(owner)
        XCTAssertTrue(bound)
        let restricted = try await restored.get(keypath: "crypto.encryptedMessages", requester: member)
        XCTAssertEqual(ExploreContract.list(from: restricted)?.count, 0)
        let retained = try await restored.get(keypath: "crypto.encryptedMessages", requester: owner)
        let item = try XCTUnwrap(ExploreContract.list(from: retained)?.first)
        try assertEnvelopeRecipients(item, [owner, member])
        let opened = try await restored.set(keypath: "crypto.openEnvelope", value: item, requester: owner)
        XCTAssertEqual(ExploreContract.object(from: opened)?["plaintext"], .string("legacy"))
    }

    func testArchiveRequiresRecipientKeyAndPreservesDecryption() async throws {
        let (chat, owner, member) = try await localChat()
        let other = await person("same UUID", uuid: member.uuid)
        try await chat.invite(other, expiresAt: nil, requester: owner)
        let accepted = await person("accepted only")
        try await invite(accepted, to: chat, by: owner)
        _ = try await chat.set(keypath: "audience.acceptInvites", value: .list([.string(accepted.uuid)]), requester: owner)
        _ = try await chat.set(keypath: "crypto.persistenceMode", value: .string("draftAndSentArchive"), requester: owner)
        for text in ["private", "shared"] {
            if text == "shared" { _ = try await chat.get(keypath: "messages", requester: member) }
            _ = try await chat.set(keypath: "compose.body", value: .string(text), requester: owner)
            let ids = text == "private" ? [owner.uuid, accepted.uuid] : [owner.uuid, member.uuid]
            let draft = try await chat.set(keypath: "crypto.prepareDraftEnvelope",
                                           value: .object(["recipientIDs": .list(ids.map(ValueType.string))]), requester: owner)
            try assertEnvelopeRecipients(draft, text == "private" ? [owner] : [owner, member])
            _ = try await chat.set(keypath: "sendComposedMessage", value: .bool(true), requester: owner)
        }
        try await attach(chat, other, .connected)
        let all = try await chat.get(keypath: "crypto.encryptedMessages", requester: owner)
        XCTAssertEqual(ExploreContract.list(from: all)?.count, 2)
        let own = try await chat.get(keypath: "crypto.encryptedMessages", requester: member)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(all), as: UTF8.self).contains(accepted.uuid))
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(own), as: UTF8.self).contains(accepted.uuid))
        let entries = try XCTUnwrap(ExploreContract.list(from: own))
        XCTAssertEqual(entries.count, 1)
        let item = try XCTUnwrap(entries.first)
        let opened = try await chat.set(keypath: "crypto.openEnvelope", value: item, requester: member)
        XCTAssertEqual(ExploreContract.object(from: opened)?["plaintext"], .string("shared"))
        XCTAssertEqual(ExploreContract.object(from: opened)?["senderVerified"], .bool(true))
        let none = try await chat.get(keypath: "crypto.encryptedMessages", requester: other)
        XCTAssertEqual(ExploreContract.list(from: none)?.count, 0)
        let messages = try await chat.get(keypath: "messages", requester: other)
        let state = try await chat.get(keypath: "state", requester: other)
        for history: ValueType? in [messages, ExploreContract.object(from: state)?["messages"]] {
            let rows = try XCTUnwrap(ExploreContract.list(from: history))
            XCTAssertEqual(rows.count, 2)
            for row in rows {
                let summary = try XCTUnwrap(ExploreContract.object(from: ExploreContract.object(from: row)?["crypto"]))
                XCTAssertEqual(summary["recipientCount"], .integer(0))
                XCTAssertEqual(summary["lastOpenRecipientUUID"], .null)
            }
        }
    }

    func testOwnerSeesDisplacedEnrolledKeyAndOnlyOnePendingDelivery() async throws {
        let owner = await person("owner")
        let first = await person("first")
        let other = await person("next", uuid: first.uuid)
        let chat = await ChatCell(owner: owner)
        try await invite(first, to: chat, by: owner)
        try await attach(chat, first, .connected)
        try await invite(other, to: chat, by: owner)
        let direct = try await chat.get(keypath: "audience.invitations", requester: owner)
        let audience = try await chat.get(keypath: "audience", requester: owner)
        let summary = try XCTUnwrap(ExploreContract.object(from: audience))
        XCTAssertEqual(summary["pendingInviteCount"], .integer(1))
        for value: ValueType? in [direct, summary["invitations"]] {
            let rows = try XCTUnwrap(ExploreContract.list(from: value))
            XCTAssertEqual(rows.count, 2)
            for (identity, status) in [(first, "member"), (other, "pending")] {
                let key = try XCTUnwrap(identity.signingPublicKeyFingerprint)
                let match = rows.first { ExploreContract.object(from: $0)?["signingKeyFingerprint"] == .string(key) }
                XCTAssertEqual(ExploreContract.object(from: match)?["status"], .string(status))
            }
        }
    }

    func testPeerAndSameUUIDWrongKeyCannotDeliverSignedAcceptance() async throws {
        let owner = await person("owner")
        let guest = await person("guest")
        let peer = await person("peer")
        let wrong = await person("wrong", uuid: guest.uuid)
        let chat = await ChatCell(owner: owner)
        try await chat.invite(peer, expiresAt: nil, requester: owner)
        try await attach(chat, peer, .connected)
        try await invite(guest, to: chat, by: owner)
        let issued = try await chat.set(keypath: "audience.generateInvitationArtifacts", value: .bool(true), requester: owner)
        let artifact = try XCTUnwrap(ExploreContract.list(from: issued)?.first)
        let node = await ChatCell(owner: guest)
        let reply = try await node.set(keypath: "audience.generateInvitationAcceptance", value: artifact, requester: guest)
        let payload = ValueType.object(["artifact": artifact, "acceptance": try XCTUnwrap(reply)])
        for presenter in [peer, wrong, guest.publicIdentitySnapshot()] {
            try await denied {
                _ = try await chat.set(keypath: "audience.acceptInvitationArtifact", value: payload, requester: presenter)
            }
            try await denied {
                _ = try await chat.set(keypath: "audience.inspectInvitationArtifact", value: artifact, requester: presenter)
            }
        }
        let pending = try await chat.get(keypath: "audience.invitationArtifacts", requester: owner)
        XCTAssertEqual(ExploreContract.list(from: pending)?.count, 1)
        try await chat.applyAdmissionConditions([.invitationAccepted], requester: owner)
        try await attach(chat, guest, .signContract)
        _ = try await chat.set(keypath: "audience.acceptInvitationArtifact", value: payload, requester: guest)
        try await attach(chat, guest, .connected)
        await chat.removeMember(uuid: guest.uuid, requester: owner)
        try await invite(guest, to: chat, by: owner)
        try await denied {
            _ = try await chat.set(keypath: "audience.acceptInvitationArtifact", value: payload, requester: guest)
        }
        try await attach(chat, guest, .signContract)
    }

    func testOldChatDropsUnusedDeliveryPreservesHistoryAndRequiresReinvitation() async throws {
        let owner = await person("owner")
        let guest = await person("guest")
        let chat = await ChatCell(owner: owner)
        try await chat.applyAdmissionConditions([.member], requester: owner)
        try await invite(guest, to: chat, by: owner)
        _ = try await chat.set(keypath: "sendMessage", value: .string("history"), requester: owner)
        typealias Row = [String: Any]
        var saved = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(chat)) as? Row)
        saved.removeValue(forKey: "groupInvitations")
        var rows = try XCTUnwrap(saved["invitationRecordsByIdentityUUID"] as? [String: Row])
        let removedBinding = rows[guest.uuid]?.removeValue(forKey: "groupID")
        XCTAssertNotNil(removedBinding)
        saved["invitationRecordsByIdentityUUID"] = rows
        let bytes = try JSONSerialization.data(withJSONObject: saved)
        let restored = try JSONDecoder().decode(ChatCell.self, from: bytes)
        let rebound = await restored.bindStoredOwnerToRuntimeIdentity(owner)
        XCTAssertTrue(rebound)
        let list = try await restored.get(keypath: "audience.invitations", requester: owner)
        XCTAssertEqual(ExploreContract.list(from: list)?.count, 0)
        try await attach(restored, guest, .signContract)
        // The oldest representation had only a recipient index.
        saved.removeValue(forKey: "invitationRecordsByIdentityUUID")
        saved["invitedIdentitiesByUUID"] = [guest.uuid: try XCTUnwrap(rows[guest.uuid]?["identity"])]
        let indexOnly = try JSONDecoder().decode(ChatCell.self, from: JSONSerialization.data(withJSONObject: saved))
        let bound = await indexOnly.bindStoredOwnerToRuntimeIdentity(owner)
        XCTAssertTrue(bound)
        try await attach(indexOnly, guest, .signContract)
        try await invite(guest, to: restored, by: owner)
        try await attach(restored, guest, .connected)
        let read = try await restored.get(keypath: "messages", requester: guest)
        let content = try JSONDecoder().decode(ChatContent.self, from: bytes)
        for history in [read, content.messages(scopeID: restored.uuid)] {
            let first = try XCTUnwrap(ExploreContract.list(from: history)?.first)
            let fields = try XCTUnwrap(ExploreContract.object(from: first))
            XCTAssertEqual(ExploreContract.string(from: fields["ownerUUID"]), owner.uuid)
            XCTAssertEqual(ExploreContract.string(from: fields["content"]), "history")
        }
    }
}
