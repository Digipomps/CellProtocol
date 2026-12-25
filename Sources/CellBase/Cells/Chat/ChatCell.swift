// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif

public final class ChatCell: GeneralCell {
    private enum ChatInvitationArtifactInspectionState: String, Codable {
        case notFound
        case notIssued
        case issued
        case expired
        case consumed
        case revoked
        case declined
        case superseded

        var acceptanceAllowed: Bool {
            self == .issued
        }
    }

    private enum ChatAudienceMode: String, Codable {
        case contextMembers
        case invitedIdentities
        case hybrid

        var label: String {
            switch self {
            case .contextMembers:
                return "Context members"
            case .invitedIdentities:
                return "Invited identities"
            case .hybrid:
                return "Hybrid"
            }
        }

        var summary: String {
            switch self {
            case .contextMembers:
                return "Bruk kjente deltakere og kontekstmedlemmer som mottakere."
            case .invitedIdentities:
                return "Bruk bare eksplisitt inviterte identities som mottakere."
            case .hybrid:
                return "Bruk både kontekstmedlemmer og eksplisitt inviterte identities."
            }
        }
    }

    private enum ChatInvitationStatus: String, Codable {
        case pending
        case accepted
        case declined
        case revoked

        var label: String {
            switch self {
            case .pending:
                return "Pending"
            case .accepted:
                return "Accepted"
            case .declined:
                return "Declined"
            case .revoked:
                return "Revoked"
            }
        }

        var isResolvedRecipient: Bool {
            self == .accepted
        }
    }

    private enum ChatEncryptedPersistenceMode: String, Codable {
        case draftCacheOnly
        case draftAndSentArchive

        var label: String {
            switch self {
            case .draftCacheOnly:
                return "Draft cache only"
            case .draftAndSentArchive:
                return "Draft + sent archive"
            }
        }

        var summary: String {
            switch self {
            case .draftCacheOnly:
                return "Behold bare requester-scopet draft-envelope-cache. Sendte meldinger lagres som vanlig plaintext historikk."
            case .draftAndSentArchive:
                return "Behold draft-envelope-cache og arkiver krypterte companion-envelopes for sendte composed meldinger lokalt."
            }
        }

        var archivesSentEncryptedCompanions: Bool {
            self == .draftAndSentArchive
        }
    }

    private struct ChatParticipantRecord: Codable {
        var id: String
        var displayName: String
        var joinedAt: String
        var lastSeenAt: String
        var messageCount: Int
        var lastAction: String
        var presence: String

        func objectValue(presentationScopeID: String) -> Object {
            [
                "id": .string(id),
                "displayName": .string(displayName),
                "joinedAt": .string(joinedAt),
                "lastSeenAt": .string(lastSeenAt),
                "messageCount": .integer(messageCount),
                "lastAction": .string(lastAction),
                "presence": .string(presence),
                "initials": .string(ChatPresentation.initials(from: displayName)),
                "presentation": .object(ChatPresentation.participantPresentation(
                    displayName: displayName,
                    scopeID: presentationScopeID,
                    participantID: id
                )),
                "presenceLabel": .string(ChatPresentation.presenceLabel(for: presence, lastAction: lastAction)),
                "joinedDisplay": .string(ChatPresentation.absoluteTimestamp(from: joinedAt)),
                "lastSeenDisplay": .string(ChatPresentation.absoluteTimestamp(from: lastSeenAt)),
                "lastSeenRelative": .string(ChatPresentation.relativeTimestamp(from: lastSeenAt)),
                "messageCountLabel": .string(ChatPresentation.messageCountLabel(messageCount)),
                "activitySummary": .string(ChatPresentation.activitySummary(messageCount: messageCount, lastSeenAt: lastSeenAt))
            ]
        }
    }

    private struct ChatComposerDraft: Codable {
        var body: String
        var contentType: String

        static var empty: ChatComposerDraft {
            ChatComposerDraft(body: "", contentType: ChatCell.defaultContentType)
        }

        func objectValue() -> Object {
            [
                "body": .string(body),
                "contentType": .string(contentType)
            ]
        }
    }

    private struct ChatInvitationRecord: Codable {
        var identity: Identity
        var status: ChatInvitationStatus
        var source: String
        var createdAt: String
        var updatedAt: String
        var artifact: ChatInvitationArtifact?
        var acceptance: ChatInvitationAcceptance?
        // A chat-v1 delivery receipt. Only the corresponding GeneralCell
        // decision permits first admission. Old receipts have no binding.
        var groupID: String?

        func objectValue() -> Object {
            [
                "identityUUID": .string(identity.uuid),
                "displayName": .string(identity.displayName),
                "status": .string(status.rawValue),
                "statusLabel": .string(status.label),
                "source": .string(source),
                "createdAt": .string(createdAt),
                "updatedAt": .string(updatedAt),
                "isResolvedRecipient": .bool(status.isResolvedRecipient),
                "hasKeyAgreementKey": .bool(identity.publicKeyAgreementSecureKey != nil),
                "hasSigningKey": .bool(identity.publicSecureKey != nil),
                "artifactAvailable": .bool(artifact != nil),
                "artifactInvitationID": artifact.map { .string($0.invitationID) } ?? .null,
                "artifactIssuedAt": artifact.map { .string($0.createdAt) } ?? .null,
                "artifactExpiresAt": artifact.map { .string($0.expiresAt) } ?? .null,
                "artifactState": .string(artifactState),
                "artifactAcceptanceAllowed": .bool(artifactAcceptanceAllowed),
                "artifactConsumedAt": acceptance.map { .string($0.createdAt) } ?? .null,
                "proofBackedAcceptance": .bool(acceptance != nil),
                "acceptanceAvailable": .bool(acceptance != nil),
                "acceptanceID": acceptance.map { .string($0.acceptanceID) } ?? .null,
                "acceptanceCreatedAt": acceptance.map { .string($0.createdAt) } ?? .null
            ]
        }

        private var artifactState: String {
            if status == .revoked {
                return "revoked"
            }
            if status == .declined {
                return "declined"
            }
            guard let artifact else {
                return "notIssued"
            }
            if acceptance != nil {
                return "consumed"
            }
            if ChatInvitationProofUtility.isExpired(artifact.expiresAt) {
                return "expired"
            }
            return "issued"
        }

        private var artifactAcceptanceAllowed: Bool {
            artifactState == "issued"
        }
    }

    private struct ChatInvitationConsumptionRecord: Codable {
        var invitationID: String
        var acceptanceID: String
        var inviteeIdentityUUID: String
        var artifactHash: Data
        var consumedAt: String
        var priorDelivery: ChatInvitationRecord?

        func matches(artifact: ChatInvitationArtifact, acceptance: ChatInvitationAcceptance, artifactHash: Data) -> Bool {
            invitationID == artifact.invitationID &&
            acceptanceID == acceptance.acceptanceID &&
            inviteeIdentityUUID == artifact.invitedIdentity.uuid &&
            self.artifactHash == artifactHash
        }
    }

    private struct ChatInvitationArtifactLedgerRecord: Codable {
        var invitationID: String
        var invitedIdentityUUID: String
        var artifactHash: Data
        var createdAt: String
        var expiresAt: String
        var state: ChatInvitationArtifactInspectionState
        var recordStatus: ChatInvitationStatus?
        var acceptanceID: String?
        var consumedAt: String?
        var supersededByInvitationID: String?
        var supersededAt: String?
        var lastUpdatedAt: String
    }

    private struct PreparedEnvelopeDraftRecord: Codable {
        var senderIdentityUUID: String
        var senderDisplayName: String
        var contentType: String
        var recipients: [IdentityRolePublicKeyDescriptor]
        // Same order as recipients and wrapped keys. Pre-binding records lack
        // this evidence. Never infer their signers from today's membership.
        var recipientSigningFingerprints: [String]?
        var envelope: EncryptedContentEnvelope
        var updatedAt: String
    }

    private struct ChatMembershipFingerprintDescriptor: Codable {
        var audienceMode: String
        var persistenceMode: String
        var preferredSuiteID: String
        var recipientIdentityUUIDs: [String]
    }

    private struct ChatRekeyCheckpointRecord: Codable {
        var membershipVersion: Int
        var fingerprint: String
        var recipientIdentityUUIDs: [String]
        var audienceMode: String
        var suiteID: String
        var persistenceMode: String
        var envelopeGeneration: Int
        var updatedAt: String
        var reason: String

        private enum CodingKeys: String, CodingKey {
            case membershipVersion
            case fingerprint
            case recipientIdentityUUIDs
            case audienceMode
            case suiteID
            case persistenceMode
            case envelopeGeneration
            case updatedAt
            case reason
        }

        init(
            membershipVersion: Int,
            fingerprint: String,
            recipientIdentityUUIDs: [String],
            audienceMode: String,
            suiteID: String,
            persistenceMode: String,
            envelopeGeneration: Int,
            updatedAt: String,
            reason: String
        ) {
            self.membershipVersion = membershipVersion
            self.fingerprint = fingerprint
            self.recipientIdentityUUIDs = recipientIdentityUUIDs
            self.audienceMode = audienceMode
            self.suiteID = suiteID
            self.persistenceMode = persistenceMode
            self.envelopeGeneration = envelopeGeneration
            self.updatedAt = updatedAt
            self.reason = reason
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            membershipVersion = try container.decode(Int.self, forKey: .membershipVersion)
            fingerprint = try container.decode(String.self, forKey: .fingerprint)
            recipientIdentityUUIDs = try container.decode([String].self, forKey: .recipientIdentityUUIDs)
            audienceMode = try container.decode(String.self, forKey: .audienceMode)
            suiteID = try container.decode(String.self, forKey: .suiteID)
            persistenceMode = try container.decode(String.self, forKey: .persistenceMode)
            envelopeGeneration = try container.decodeIfPresent(Int.self, forKey: .envelopeGeneration) ?? 1
            updatedAt = try container.decode(String.self, forKey: .updatedAt)
            reason = try container.decode(String.self, forKey: .reason)
        }

        func objectValue() -> Object {
            [
                "membershipVersion": .integer(membershipVersion),
                "fingerprint": .string(fingerprint),
                "recipientIdentityUUIDs": .list(recipientIdentityUUIDs.map(ValueType.string)),
                "recipientCount": .integer(recipientIdentityUUIDs.count),
                "audienceMode": .string(audienceMode),
                "suiteID": .string(suiteID),
                "persistenceMode": .string(persistenceMode),
                "envelopeGeneration": .integer(envelopeGeneration),
                "updatedAt": .string(updatedAt),
                "reason": .string(reason)
            ]
        }
    }

    private struct PersistedEncryptedMessageRecord: Codable {
        var messageID: String
        var senderIdentityUUID: String
        var senderDisplayName: String
        var contentType: String
        var topic: String
        var recipients: [IdentityRolePublicKeyDescriptor]
        var recipientSigningFingerprints: [String]?
        var envelope: EncryptedContentEnvelope
        var source: String
        var persistedAt: String
        var openStatus: String
        var lastOpenedAt: String?
        var lastOpenRecipientUUID: String?
        var lastSenderVerified: Bool?
        var lastOpenError: String?
    }

    private struct ParticipantUpdate {
        var record: ChatParticipantRecord
        var shouldPublish: Bool
    }

    private static let defaultContentType = "text/plain"
    private static let markdownContentType = "text/markdown"
    private static let supportedContentCryptoSuites: [ContentCryptoSuite] = [
        .chatMessageV1
    ]
    private static let contentCryptoPolicy = ContentCryptoPolicy.chatDefault
    private static let availableFormats: [Object] = [
        [
            "id": .string("plain"),
            "label": .string("Plain text"),
            "contentType": .string(defaultContentType),
            "description": .string("Vanlig tekst uten formattering.")
        ],
        [
            "id": .string("markdown"),
            "label": .string("Markdown"),
            "contentType": .string(markdownContentType),
            "description": .string("Tekst med enkel formattering som andre klienter kan rendre.")
        ]
    ]
    private static let timestampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private var content = ChatContent()
    private var chatMessageHistory: [ChatMessage] { content.snapshot }
    private var topic: String { content.topic }
    private var messagesLimit: Int { content.messagesLimit }
    private var participantRecords = [String: ChatParticipantRecord]()
    private var participantIdentitiesByUUID = [String: Identity]()
    private var audienceMode: ChatAudienceMode = .hybrid
    private var acceptanceHandle: AdmissionFactHandle?
    // Owner presentation and signed chat-v1 delivery evidence only.
    // This cache never issues a decision or establishes membership.
    private var deliveryReceipts = [String: ChatInvitationRecord]()
    private var acceptedRecipients: [String: Identity] {
        deliveryReceipts.compactMapValues { record in
            guard record.status == .accepted, currentDecision(record) != nil ||
                (record.groupID == nil && hasStoredAgreement(for: record.identity)) else { return nil }
            return record.identity
        }
    }
    private var invitationConsumptionRecordsByInvitationID = [String: ChatInvitationConsumptionRecord]()
    private var invitationArtifactLedgerByInvitationID = [String: ChatInvitationArtifactLedgerRecord]()
    private var composerDraftsByRequester = [String: ChatComposerDraft]()
    private var preparedEnvelopeDraftsByRequester = [String: PreparedEnvelopeDraftRecord]()
    private var encryptedPersistenceMode: ChatEncryptedPersistenceMode = .draftCacheOnly
    private var encryptedMessageRecordsByMessageID = [String: PersistedEncryptedMessageRecord]()
    private var membershipVersion = 1
    private var currentMembershipFingerprint: String?
    private var currentEnvelopeGeneration = 1
    private var lastMembershipChangeAt: String?
    private var lastMembershipChangeReason: String?
    private var lastRekeyCheckpoint: ChatRekeyCheckpointRecord?
    private var running = false
    private var emitterTask: Task<Void, Never>?
    private var cellOwnedFlowEmitter: ((FlowElement) -> Void)?

    enum CodingKeys: String, CodingKey {
        case participantRecords
        case audienceMode
        case invitedIdentitiesByUUID
        case deliveryReceipts = "invitationRecordsByIdentityUUID"
        case invitationConsumptionRecordsByInvitationID
        case invitationArtifactLedgerByInvitationID
        case composerDraftsByRequester
        case preparedEnvelopeDraftsByRequester
        case encryptedPersistenceMode
        case encryptedMessageRecordsByMessageID
        case membershipVersion
        case currentMembershipFingerprint
        case currentEnvelopeGeneration
        case lastMembershipChangeAt
        case lastMembershipChangeReason
        case lastRekeyCheckpoint
        case running
        case generalCell
    }

    override var replacesDefaultGrantOnAdmissionSelection: Bool { true }

    public required init(owner: Identity) async {
        await super.init(owner: owner)
        agreementTemplate.conditions = [GeneralCell.groupInvitationCondition]
        agreementAdmissionPolicy = .automaticWhenConditionsMet
        setupPermissions()
        initializeMembershipTrackingIfNeeded(reason: "initialized")
        try? await ensureRuntimeReady()
    }

    public required init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.content = try ChatContent(from: decoder)
        self.participantRecords = try container.decodeIfPresent([String: ChatParticipantRecord].self, forKey: .participantRecords) ?? [:]
        self.audienceMode = try container.decodeIfPresent(ChatAudienceMode.self, forKey: .audienceMode) ?? .hybrid
        let legacyInvitedIdentities = try container.decodeIfPresent([String: Identity].self, forKey: .invitedIdentitiesByUUID) ?? [:]
        self.deliveryReceipts = try container.decodeIfPresent([String: ChatInvitationRecord].self, forKey: .deliveryReceipts) ?? legacyInvitedIdentities.reduce(into: [:]) { partialResult, item in
            partialResult[item.key] = ChatInvitationRecord(
                identity: item.value,
                status: .accepted,
                source: "legacyAccepted",
                createdAt: Self.timestampString(),
                updatedAt: Self.timestampString(),
                artifact: nil,
                acceptance: nil
            )
        }
        self.invitationConsumptionRecordsByInvitationID = try container.decodeIfPresent([String: ChatInvitationConsumptionRecord].self, forKey: .invitationConsumptionRecordsByInvitationID) ?? [:]
        self.invitationArtifactLedgerByInvitationID = try container.decodeIfPresent([String: ChatInvitationArtifactLedgerRecord].self, forKey: .invitationArtifactLedgerByInvitationID) ?? [:]
        self.composerDraftsByRequester = try container.decodeIfPresent([String: ChatComposerDraft].self, forKey: .composerDraftsByRequester) ?? [:]
        self.preparedEnvelopeDraftsByRequester = try container.decodeIfPresent([String: PreparedEnvelopeDraftRecord].self, forKey: .preparedEnvelopeDraftsByRequester) ?? [:]
        self.encryptedPersistenceMode = try container.decodeIfPresent(ChatEncryptedPersistenceMode.self, forKey: .encryptedPersistenceMode) ?? .draftCacheOnly
        self.encryptedMessageRecordsByMessageID = try container.decodeIfPresent([String: PersistedEncryptedMessageRecord].self, forKey: .encryptedMessageRecordsByMessageID) ?? [:]
        self.membershipVersion = try container.decodeIfPresent(Int.self, forKey: .membershipVersion) ?? 1
        self.currentMembershipFingerprint = try container.decodeIfPresent(String.self, forKey: .currentMembershipFingerprint)
        self.lastMembershipChangeAt = try container.decodeIfPresent(String.self, forKey: .lastMembershipChangeAt)
        self.lastMembershipChangeReason = try container.decodeIfPresent(String.self, forKey: .lastMembershipChangeReason)
        self.lastRekeyCheckpoint = try container.decodeIfPresent(ChatRekeyCheckpointRecord.self, forKey: .lastRekeyCheckpoint)
        self.currentEnvelopeGeneration = try container.decodeIfPresent(Int.self, forKey: .currentEnvelopeGeneration)
            ?? self.lastRekeyCheckpoint?.envelopeGeneration
            ?? 1
        self.running = try container.decodeIfPresent(Bool.self, forKey: .running) ?? false
        try super.init(from: decoder)
        // Pre-group snapshots carry no binding between a delivery and a
        // group decision. Never turn an unused legacy delivery into an invite.
        deliveryReceipts = deliveryReceipts.filter { _, receipt in
            if receipt.groupID == nil {
                return receipt.status == .accepted && hasStoredAgreement(for: receipt.identity)
            }
            return currentDecision(receipt) != nil || receipt.status == .revoked || receipt.status == .declined
        }
        normalizeInvitationArtifactLedger()
        initializeMembershipTrackingIfNeeded(reason: "decoded")

    }

    public override func installCellRuntimeBindingsForAccess() async throws {
        try await enableGroupInvitations()
        try await setupKeys(owner: owner)
    }

    deinit {
        emitterTask?.cancel()
    }

    public override func encode(to encoder: Encoder) throws {
        try readAdmissionFactState { try encodeChat(to: encoder) }
    }

    private func encodeChat(to encoder: Encoder) throws {
        try super.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try content.encode(to: encoder)
        try container.encode(participantRecords, forKey: .participantRecords)
        try container.encode(audienceMode, forKey: .audienceMode)
        try container.encode(acceptedRecipients, forKey: .invitedIdentitiesByUUID)
        try container.encode(deliveryReceipts, forKey: .deliveryReceipts)
        try container.encode(invitationConsumptionRecordsByInvitationID, forKey: .invitationConsumptionRecordsByInvitationID)
        try container.encode(invitationArtifactLedgerByInvitationID, forKey: .invitationArtifactLedgerByInvitationID)
        try container.encode(composerDraftsByRequester, forKey: .composerDraftsByRequester)
        try container.encode(preparedEnvelopeDraftsByRequester, forKey: .preparedEnvelopeDraftsByRequester)
        try container.encode(encryptedPersistenceMode, forKey: .encryptedPersistenceMode)
        try container.encode(encryptedMessageRecordsByMessageID, forKey: .encryptedMessageRecordsByMessageID)
        try container.encode(membershipVersion, forKey: .membershipVersion)
        try container.encode(currentMembershipFingerprint, forKey: .currentMembershipFingerprint)
        try container.encode(currentEnvelopeGeneration, forKey: .currentEnvelopeGeneration)
        try container.encode(lastMembershipChangeAt, forKey: .lastMembershipChangeAt)
        try container.encode(lastMembershipChangeReason, forKey: .lastMembershipChangeReason)
        try container.encode(lastRekeyCheckpoint, forKey: .lastRekeyCheckpoint)
        try container.encode(running, forKey: .running)
    }

    public override func flow(requester: Identity) async throws -> AnyPublisher<FlowElement, Error> {
        let publisher = try await super.flow(requester: requester)
        let update = observeParticipant(requester: requester, action: "subscribed")
        if update.shouldPublish {
            publishParticipantEvent(update.record, requester: requester)
            publishStatusEvent(requester: requester)
        }
        return publisher
    }

    private func setupPermissions() {
        agreementTemplate.addGrant("r---", for: "feed")
        agreementTemplate.addGrant("rw--", for: "chat")
        agreementTemplate.addGrant("rw--", for: "status")
        agreementTemplate.addGrant("rw--", for: "state")
        agreementTemplate.addGrant("rw--", for: "messages")
        agreementTemplate.addGrant("rw--", for: "participants")
        agreementTemplate.addGrant("r---", for: "members")
        agreementTemplate.addGrant("r---", for: "isMember")
        agreementTemplate.addGrant("r---", for: "audience")
        agreementTemplate.addGrant("r---", for: "audience.mode")
        agreementTemplate.addGrant("r---", for: "audience.inheritedRecipients")
        agreementTemplate.addGrant("-w--", for: "audience.inspectInvitationArtifact")
        agreementTemplate.addGrant("rw--", for: "compose")
        agreementTemplate.addGrant("rw--", for: "compose.body")
        agreementTemplate.addGrant("rw--", for: "compose.contentType")
        agreementTemplate.addGrant("rw--", for: "compose.state")
        agreementTemplate.addGrant("rw--", for: "compose.previewRows")
        agreementTemplate.addGrant("r---", for: "crypto")
        agreementTemplate.addGrant("r---", for: "crypto.state")
        agreementTemplate.addGrant("r---", for: "crypto.policy")
        agreementTemplate.addGrant("r---", for: "crypto.supportedSuites")
        agreementTemplate.addGrant("r---", for: "crypto.recipients")
        agreementTemplate.addGrant("r---", for: "crypto.membership")
        agreementTemplate.addGrant("r---", for: "crypto.rekeyStatus")
        agreementTemplate.addGrant("r---", for: "crypto.persistencePolicy")
        agreementTemplate.addGrant("r---", for: "crypto.persistenceMode")
        agreementTemplate.addGrant("r---", for: "crypto.encryptedMessages")
        agreementTemplate.addGrant("r---", for: "crypto.draftEnvelope")
        agreementTemplate.addGrant("rw--", for: "crypto.persistenceMode")
        agreementTemplate.addGrant("rw--", for: "crypto.requestRekey")
        agreementTemplate.addGrant("rw--", for: "crypto.prepareDraftEnvelope")
        agreementTemplate.addGrant("rw--", for: "crypto.openEnvelope")
        agreementTemplate.addGrant("rw--", for: "crypto.clearDraftEnvelope")
        agreementTemplate.addGrant("rw--", for: "crypto.clearEncryptedMessages")
        agreementTemplate.addGrant("rw--", for: "sendMessage")
        agreementTemplate.addGrant("rw--", for: "sendComposedMessage")
        agreementTemplate.addGrant("rw--", for: "clearComposer")
        agreementTemplate.addGrant("rw--", for: "addMessage")
        agreementTemplate.addGrant("rw--", for: "start")
        agreementTemplate.addGrant("rw--", for: "stop")
    }

    private func setupKeys(owner: Identity) async throws {
        guard let cellOwnedFlowEmitter = await makeCellOwnedFlowEmitterForRuntimeBinding(
            requester: owner
        ) else {
            throw FlowError.denied
        }
        self.cellOwnedFlowEmitter = cellOwnedFlowEmitter
        // Strict Explore mode rejects handler registration unless the complete
        // contract is already present. Keep contract publication and dispatch
        // installation in the same readiness transaction, in that order.
        await registerContracts(requester: owner)

        await registerGet(key: "status", owner: owner) { [weak self] requester in
            guard let self else { return .string("failure") }
            guard await self.canRead(requester, keypath: "status") else { return .string("denied") }
            let update = self.observeParticipant(requester: requester, action: "status")
            if update.shouldPublish {
                self.publishParticipantEvent(update.record, requester: requester)
                self.publishStatusEvent(requester: requester)
            }
            return .string(self.statusSummary())
        }

        await registerGet(key: "state", owner: owner) { [weak self] requester in
            guard let self else { return .string("failure") }
            guard await self.canRead(requester, keypath: "state") else { return .string("denied") }
            let update = self.observeParticipant(requester: requester, action: "state")
            if update.shouldPublish {
                self.publishParticipantEvent(update.record, requester: requester)
                self.publishStatusEvent(requester: requester)
            }
            return .object(await self.statePayload(for: requester))
        }

        await registerGet(key: "messages", owner: owner) { [weak self] requester in
            guard let self else { return .string("failure") }
            guard await self.canRead(requester, keypath: "messages") else { return .string("denied") }
            let update = self.observeParticipant(requester: requester, action: "messages")
            if update.shouldPublish {
                self.publishParticipantEvent(update.record, requester: requester)
            }
            return self.messagesPayload(for: requester)
        }

        await registerGet(key: "participants", owner: owner) { [weak self] requester in
            guard let self else { return .string("failure") }
            guard await self.canRead(requester, keypath: "participants") else { return .string("denied") }
            let update = self.observeParticipant(requester: requester, action: "participants")
            if update.shouldPublish {
                self.publishParticipantEvent(update.record, requester: requester)
                self.publishStatusEvent(requester: requester)
            }
            return self.participantsPayload()
        }

        await registerGet(key: "members", owner: owner) { [weak self] requester in
            guard let self else { return .string("failure") }
            guard await self.canRead(requester, keypath: "members") else { return .string("denied") }
            return self.participantsPayload()
        }

        await registerGet(key: "audience", owner: owner) { [weak self] requester in
            guard let self else { return .string("failure") }
            guard await self.canRead(requester, keypath: "audience") else { return .string("denied") }
            return .object(await self.audiencePayload(for: requester))
        }

        await registerGet(key: "audience.mode", owner: owner) { [weak self] requester in
            guard let self else { return .string("failure") }
            guard await self.canRead(requester, keypath: "audience.mode") else { return .string("denied") }
            return .string(self.audienceMode.rawValue)
        }

        await registerSet(key: "audience.mode", owner: owner) { [weak self] requester, payload in
            guard let self else { return .string("failure") }
            guard await self.canWrite(requester, keypath: "audience.mode") else { return .string("denied") }
            guard let mode = ChatAudienceMode(rawValue: self.stringValue(payload) ?? "") else {
                return .string("error: unsupported audience mode")
            }
            self.audienceMode = mode
            self.noteAudienceMembershipMutation(reason: "audienceModeChanged")
            self.invalidateAllPreparedEnvelopeDrafts()
            return .object(await self.audiencePayload(for: requester))
        }

        await registerGet(key: "audience.inheritedRecipients", owner: owner) { [weak self] requester in
            guard let self else { return .string("failure") }
            guard await self.canRead(requester, keypath: "audience.inheritedRecipients") else { return .string("denied") }
            if self.owner.referencesSameSigningIdentity(as: requester) {
                return .list(self.contextAudienceRecipientObjects())
            }
            let members = await self.authorizationMembers()
            return .list(self.contextAudienceRecipientObjects([self.owner] + members))
        }

        await registerGet(key: "audience.invitedRecipients", owner: owner) { [weak self] requester in
            guard let self else { return .string("failure") }
            guard await self.canRead(requester, keypath: "audience.invitedRecipients") else { return .string("denied") }
            return .list(self.invitedAudienceRecipientObjects())
        }

        await registerGet(key: "audience.resolvedRecipients", owner: owner) { [weak self] requester in
            guard let self else { return .string("failure") }
            guard await self.canRead(requester, keypath: "audience.resolvedRecipients") else { return .string("denied") }
            return .list(self.resolvedAudienceRecipientObjects())
        }

        await registerGet(key: "audience.invitations", owner: owner) { [weak self] requester in
            guard let self else { return .string("failure") }
            guard await self.canRead(requester, keypath: "audience.invitations") else { return .string("denied") }
            return .list(self.invitationObjects(members: await self.authorizationMembers()))
        }

        await registerGet(key: "audience.invitationLedger", owner: owner) { [weak self] requester in
            guard let self else { return .string("failure") }
            guard await self.canRead(requester, keypath: "audience.invitationLedger") else { return .string("denied") }
            return .list(self.invitationArtifactLedgerObjects())
        }

        await registerGet(key: "audience.invitationArtifacts", owner: owner) { [weak self] requester in
            guard let self else { return .string("failure") }
            guard await self.canRead(requester, keypath: "audience.invitationArtifacts") else { return .string("denied") }
            return .list(self.invitationArtifactObjects())
        }

        await registerSet(key: "audience.inspectInvitationArtifact", owner: owner) { [weak self] requester, payload in
            guard let self else { return .string("failure") }
            guard await self.canWrite(requester, keypath: "audience.inspectInvitationArtifact") else { return .string("denied") }
            return await self.inspectInvitationArtifact(payload: payload, requester: requester)
        }

        await registerSet(key: "audience.inviteIdentities", owner: owner) { [weak self] requester, payload in
            guard let self else { return .string("failure") }
            guard await self.canWrite(requester, keypath: "audience.inviteIdentities") else { return .string("denied") }
            return .object(try await self.inviteIdentities(from: payload, source: "manual", requester: requester))
        }

        await registerSet(key: "audience.generateInvitationArtifacts", owner: owner) { [weak self] requester, payload in
            guard let self else { return .string("failure") }
            guard await self.canWrite(requester, keypath: "audience.generateInvitationArtifacts") else { return .string("denied") }
            return await self.generateInvitationArtifacts(from: payload, requester: requester)
        }

        await registerSet(key: "audience.generateInvitationAcceptance", owner: owner) { [weak self] requester, payload in
            guard let self else { return .string("failure") }
            guard await self.canWrite(requester, keypath: "audience.generateInvitationAcceptance") else { return .string("denied") }
            return await self.generateInvitationAcceptance(payload: payload, requester: requester)
        }

        await registerSet(key: "audience.acceptInvitationArtifact", owner: owner) { [weak self] requester, payload in
            guard let self else { return .string("failure") }
            guard await self.canWrite(requester, keypath: "audience.acceptInvitationArtifact") else { return .string("denied") }
            return await self.acceptInvitationArtifact(payload: payload, requester: requester)
        }

        let member = ChatAdmissionCondition.member
        try await registerAdmissionFact(name: member.rawValue, keypath: member.keypath) { subject in
            // Only issued while rechecking an auditor-installed, owner-signed
            // contract after fresh proof of this exact signing identity.
            subject.checkingInstalledContract
        }
        let accepted = ChatAdmissionCondition.invitationAccepted
        acceptanceHandle = try await registerAdmissionFact(name: accepted.rawValue, keypath: accepted.keypath) { [weak self] subject in
            guard let self else { throw FlowError.denied }
            return try self.readAdmissionFactState { try self.hasSignedAcceptance(for: subject) }
        }
        try await registerAdmissionFactSelection(keypath: "audience.admissionConditions")

        await registerSet(key: "audience.acceptInvites", owner: owner) { [weak self] requester, payload in
            guard let self else { return .string("failure") }
            guard await self.canWrite(requester, keypath: "audience.acceptInvites") else { return .string("denied") }
            return try await self.updateInvitationStatuses(from: payload, to: .accepted, requester: requester)
        }

        await registerSet(key: "audience.declineInvites", owner: owner) { [weak self] requester, payload in
            guard let self else { return .string("failure") }
            guard await self.canWrite(requester, keypath: "audience.declineInvites") else { return .string("denied") }
            return try await self.updateInvitationStatuses(from: payload, to: .declined, requester: requester)
        }

        await registerSet(key: "audience.revokeInvites", owner: owner) { [weak self] requester, payload in
            guard let self else { return .string("failure") }
            guard await self.canWrite(requester, keypath: "audience.revokeInvites") else { return .string("denied") }
            return try await self.updateInvitationStatuses(from: payload, to: .revoked, requester: requester)
        }

        await registerSet(key: "audience.removeContextMembers", owner: owner) { [weak self] requester, payload in
            guard let self else { return .string("failure") }
            guard await self.canWrite(requester, keypath: "audience.removeContextMembers") else { return .string("denied") }
            return try await self.removeContextMembers(from: payload, requester: requester)
        }

        await registerSet(key: "audience.clearInvites", owner: owner) { [weak self] requester, payload in
            guard let self else { return .string("failure") }
            guard await self.canWrite(requester, keypath: "audience.clearInvites") else { return .string("denied") }
            guard self.isSupportedTriggerPayload(payload) else { return .string("error: invalid trigger payload") }
            let decisions = self.localGroupInvitations
            for decision in decisions {
                try await self.revokeInvitation(id: decision.id, requester: requester)
            }
            try await self.withdrawLegacyDeliveries(requester: requester)
            await self.withAdmissionFactChanges { _ in
                self.persistInvitationArtifactLedgerBeforeClearingInvites()
                self.deliveryReceipts.removeAll()
                self.noteAudienceMembershipMutation(reason: "invitesCleared")
                self.invalidateAllPreparedEnvelopeDrafts()
            }
            return .object(await self.audiencePayload(for: requester))
        }

        await registerGet(key: "compose.body", owner: owner) { [weak self] requester in
            guard let self else { return .string("failure") }
            guard await self.canRead(requester, keypath: "compose.body") else { return .string("denied") }
            let update = self.observeParticipant(requester: requester, action: "compose")
            if update.shouldPublish {
                self.publishParticipantEvent(update.record, requester: requester)
            }
            return .string(self.draft(for: requester).body)
        }

        await registerGet(key: "compose.contentType", owner: owner) { [weak self] requester in
            guard let self else { return .string("failure") }
            guard await self.canRead(requester, keypath: "compose.contentType") else { return .string("denied") }
            return .string(self.draft(for: requester).contentType)
        }

        await registerGet(key: "compose.availableFormats", owner: owner) { [weak self] requester in
            guard let self else { return .string("failure") }
            guard await self.canRead(requester, keypath: "compose.availableFormats") else { return .string("denied") }
            return .list(Self.availableFormats.map(ValueType.object))
        }

        await registerGet(key: "compose.state", owner: owner) { [weak self] requester in
            guard let self else { return .string("failure") }
            guard await self.canRead(requester, keypath: "compose.state") else { return .string("denied") }
            let update = self.observeParticipant(requester: requester, action: "compose")
            if update.shouldPublish {
                self.publishParticipantEvent(update.record, requester: requester)
            }
            return .object(self.composerStatePayload(for: requester))
        }

        await registerGet(key: "compose.previewRows", owner: owner) { [weak self] requester in
            guard let self else { return .string("failure") }
            guard await self.canRead(requester, keypath: "compose.previewRows") else { return .string("denied") }
            return .list([.object(self.composerStatePayload(for: requester))])
        }

        await registerGet(key: "crypto", owner: owner) { [weak self] requester in
            guard let self else { return .string("failure") }
            guard await self.canRead(requester, keypath: "crypto") else { return .string("denied") }
            return .object(self.cryptoStatePayload(for: requester))
        }

        await registerGet(key: "crypto.state", owner: owner) { [weak self] requester in
            guard let self else { return .string("failure") }
            guard await self.canRead(requester, keypath: "crypto.state") else { return .string("denied") }
            return .object(self.cryptoStatePayload(for: requester))
        }

        await registerGet(key: "crypto.policy", owner: owner) { [weak self] requester in
            guard let self else { return .string("failure") }
            guard await self.canRead(requester, keypath: "crypto.policy") else { return .string("denied") }
            return .object(Self.contentCryptoPolicyObject())
        }

        await registerGet(key: "crypto.supportedSuites", owner: owner) { [weak self] requester in
            guard let self else { return .string("failure") }
            guard await self.canRead(requester, keypath: "crypto.supportedSuites") else { return .string("denied") }
            return .list(Self.supportedContentCryptoSuites.map { .object(Self.contentCryptoSuiteObject($0)) })
        }

        await registerGet(key: "crypto.recipients", owner: owner) { [weak self] requester in
            guard let self else { return .string("failure") }
            guard await self.canRead(requester, keypath: "crypto.recipients") else { return .string("denied") }
            return .list(await self.cryptoRecipientObjects(for: requester))
        }

        await registerGet(key: "crypto.membership", owner: owner) { [weak self] requester in
            guard let self else { return .string("failure") }
            guard await self.canRead(requester, keypath: "crypto.membership") else { return .string("denied") }
            return .object(self.cryptoMembershipPayload())
        }

        await registerGet(key: "crypto.rekeyStatus", owner: owner) { [weak self] requester in
            guard let self else { return .string("failure") }
            guard await self.canRead(requester, keypath: "crypto.rekeyStatus") else { return .string("denied") }
            return .object(self.cryptoRekeyStatusPayload())
        }

        await registerGet(key: "crypto.persistencePolicy", owner: owner) { [weak self] requester in
            guard let self else { return .string("failure") }
            guard await self.canRead(requester, keypath: "crypto.persistencePolicy") else { return .string("denied") }
            return .object(self.cryptoPersistencePolicyPayload())
        }

        await registerGet(key: "crypto.persistenceMode", owner: owner) { [weak self] requester in
            guard let self else { return .string("failure") }
            guard await self.canRead(requester, keypath: "crypto.persistenceMode") else { return .string("denied") }
            return .string(self.encryptedPersistenceMode.rawValue)
        }

        await registerSet(key: "crypto.persistenceMode", owner: owner) { [weak self] requester, payload in
            guard let self else { return .string("failure") }
            guard await self.canWrite(requester, keypath: "crypto.persistenceMode") else { return .string("denied") }
            guard let mode = ChatEncryptedPersistenceMode(rawValue: self.stringValue(payload) ?? "") else {
                return .string("error: unsupported encrypted persistence mode")
            }
            self.encryptedPersistenceMode = mode
            self.noteAudienceMembershipMutation(reason: "persistenceModeChanged")
            self.invalidateAllPreparedEnvelopeDrafts()
            return .object(self.cryptoPersistencePolicyPayload())
        }

        await registerGet(key: "crypto.encryptedMessages", owner: owner) { [weak self] requester in
            guard let self else { return .string("failure") }
            guard await self.canRead(requester, keypath: "crypto.encryptedMessages") else { return .string("denied") }
            return .list(await self.persistedEncryptedMessageObjects(for: requester))
        }

        await registerGet(key: "crypto.draftEnvelope", owner: owner) { [weak self] requester in
            guard let self else { return .string("failure") }
            guard await self.canRead(requester, keypath: "crypto.draftEnvelope") else { return .string("denied") }
            return await self.preparedEnvelopeDraftValue(for: requester)
        }

        await registerSet(key: "crypto.prepareDraftEnvelope", owner: owner) { [weak self] requester, payload in
            guard let self else { return .string("failure") }
            guard await self.canWrite(requester, keypath: "crypto.prepareDraftEnvelope") else { return .string("denied") }
            return await self.prepareDraftEnvelope(payload: payload, requester: requester)
        }

        await registerSet(key: "crypto.requestRekey", owner: owner) { [weak self] requester, payload in
            guard let self else { return .string("failure") }
            guard await self.canWrite(requester, keypath: "crypto.requestRekey") else { return .string("denied") }
            return .object(self.requestRekey(payload: payload))
        }

        await registerSet(key: "crypto.openEnvelope", owner: owner) { [weak self] requester, payload in
            guard let self else { return .string("failure") }
            guard await self.canWrite(requester, keypath: "crypto.openEnvelope") else { return .string("denied") }
            return await self.openEnvelope(payload: payload, requester: requester)
        }

        await registerSet(key: "crypto.clearDraftEnvelope", owner: owner) { [weak self] requester, payload in
            guard let self else { return .string("failure") }
            guard await self.canWrite(requester, keypath: "crypto.clearDraftEnvelope") else { return .string("denied") }
            guard self.isSupportedTriggerPayload(payload) else { return .string("error: invalid trigger payload") }
            self.clearPreparedEnvelopeDraft(for: requester)
            return .null
        }

        await registerSet(key: "crypto.clearEncryptedMessages", owner: owner) { [weak self] requester, payload in
            guard let self else { return .string("failure") }
            guard await self.canWrite(requester, keypath: "crypto.clearEncryptedMessages") else { return .string("denied") }
            guard self.isSupportedTriggerPayload(payload) else { return .string("error: invalid trigger payload") }
            self.encryptedMessageRecordsByMessageID.removeAll()
            return .null
        }

        await registerGet(key: "start", owner: owner) { [weak self] requester in
            guard let self else { return .string("failure") }
            guard await self.canWrite(requester, keypath: "start") else { return .string("denied") }
            return await self.startEmitter(requester: requester)
        }

        await registerGet(key: "stop", owner: owner) { [weak self] requester in
            guard let self else { return .string("failure") }
            guard await self.canWrite(requester, keypath: "stop") else { return .string("denied") }
            return await self.stopEmitter(requester: requester)
        }

        await registerSet(key: "start", owner: owner) { [weak self] requester, payload in
            guard let self else { return .string("failure") }
            guard await self.canWrite(requester, keypath: "start") else { return .string("denied") }
            guard self.isSupportedTriggerPayload(payload) else { return .string("error: invalid trigger payload") }
            return await self.startEmitter(requester: requester)
        }

        await registerSet(key: "stop", owner: owner) { [weak self] requester, payload in
            guard let self else { return .string("failure") }
            guard await self.canWrite(requester, keypath: "stop") else { return .string("denied") }
            guard self.isSupportedTriggerPayload(payload) else { return .string("error: invalid trigger payload") }
            return await self.stopEmitter(requester: requester)
        }

        await registerSet(key: "compose.body", owner: owner) { [weak self] requester, payload in
            guard let self else { return .string("failure") }
            guard await self.canWrite(requester, keypath: "compose.body") else { return .string("denied") }
            let body = self.stringValue(payload) ?? ""
            self.setDraftBody(body, requester: requester)
            let update = self.observeParticipant(requester: requester, action: "compose")
            if update.shouldPublish {
                self.publishParticipantEvent(update.record, requester: requester)
            }
            return .string(body)
        }

        await registerSet(key: "compose.contentType", owner: owner) { [weak self] requester, payload in
            guard let self else { return .string("failure") }
            guard await self.canWrite(requester, keypath: "compose.contentType") else { return .string("denied") }
            let normalized = ChatContent.normalizedContentType(from: self.stringValue(payload))
            self.setDraftContentType(normalized, requester: requester)
            return .string(normalized)
        }

        await registerSet(key: "sendMessage", owner: owner) { [weak self] requester, payload in
            guard let self else { return .string("failure") }
            guard await self.canWrite(requester, keypath: "sendMessage") else { return .string("denied") }
            return await self.sendMessage(payload: payload, requester: requester)
        }

        await registerSet(key: "addMessage", owner: owner) { [weak self] requester, payload in
            guard let self else { return .string("failure") }
            guard await self.canWrite(requester, keypath: "addMessage") else { return .string("denied") }
            return await self.sendMessage(payload: payload, requester: requester)
        }

        await registerSet(key: "sendComposedMessage", owner: owner) { [weak self] requester, payload in
            guard let self else { return .string("failure") }
            guard await self.canWrite(requester, keypath: "sendComposedMessage") else { return .string("denied") }
            guard self.isSupportedTriggerPayload(payload) else { return .string("error: invalid trigger payload") }
            return await self.sendComposedMessage(requester: requester)
        }

        await registerSet(key: "clearComposer", owner: owner) { [weak self] requester, payload in
            guard let self else { return .string("failure") }
            guard await self.canWrite(requester, keypath: "clearComposer") else { return .string("denied") }
            guard self.isSupportedTriggerPayload(payload) else { return .string("error: invalid trigger payload") }
            self.clearDraft(for: requester, keepContentType: true)
            return .object(self.draft(for: requester).objectValue())
        }

    }

    override var legacyMembershipPath: String? { "target.\(ChatAdmissionCondition.member.keypath)" }

    override var legacyInvitationPaths: [String] {
        ChatAdmissionCondition.allCases.map { "target.\($0.keypath)" }
    }

    override func didWithdrawGroupAccess(uuid: String, fingerprint: String?, invitationID: String?) {
        guard uuid != owner.uuid else { return }
        for (id, consumption) in invitationConsumptionRecordsByInvitationID {
            guard let prior = consumption.priorDelivery, prior.identity.uuid == uuid,
                  fingerprint == nil || prior.identity.signingPublicKeyFingerprint == fingerprint,
                  invitationID == nil || prior.groupID == invitationID else { continue }
            invitationConsumptionRecordsByInvitationID[id]?.priorDelivery = nil
        }
        if var receipt = deliveryReceipts[uuid],
           fingerprint == nil || receipt.identity.signingPublicKeyFingerprint == fingerprint,
           invitationID == nil || receipt.groupID == invitationID {
            receipt.status = .revoked
            receipt.updatedAt = Self.timestampString()
            if let artifact = receipt.artifact {
                syncInvitationArtifactLedger(for: artifact, record: receipt, stateOverride: .revoked, at: receipt.updatedAt)
            }
            // Retain the delivery history for owner inspection after a
            // revocation. Full removal also forgets the delivery target.
            deliveryReceipts[uuid] = invitationID == nil ? nil : receipt
        }
        if fingerprint == nil || participantIdentitiesByUUID[uuid]?.signingPublicKeyFingerprint == fingerprint {
            participantIdentitiesByUUID.removeValue(forKey: uuid)
            participantRecords.removeValue(forKey: uuid)
            composerDraftsByRequester.removeValue(forKey: uuid)
        }
        noteAudienceMembershipMutation(reason: invitationID == nil ? "contextMembersRemoved" : "invitationStatusChanged:revoked")
        invalidateAllPreparedEnvelopeDrafts()
    }

    override func requiresOwnerProof(at keypath: String, access: String) -> Bool {
        if keypath == "members" { return access != "r---" }
        // Preparation resolves recipients internally. Standalone rosters and
        // rekey checkpoints would reveal changes and past recipients.
        if ["crypto.recipients", "crypto.membership", "crypto.rekeyStatus", "crypto.requestRekey"].contains(keypath) {
            return true
        }
        guard keypath == "audience" || keypath.hasPrefix("audience.") else { return false }
        if access == "r---" {
            return !["audience", "audience.mode", "audience.inheritedRecipients"].contains(keypath)
        }
        return keypath != "audience.inspectInvitationArtifact"
    }

    private func canRead(_ requester: Identity, keypath: String) async -> Bool {
        if requiresOwnerProof(at: keypath, access: "r---") {
            return await provesOwner(requester)
        }
        let directAccess = await validateAccess("r---", at: keypath, for: requester)
        if directAccess {
            return true
        }
        return await validateAccess("r---", at: "chat", for: requester)
    }

    private func canWrite(_ requester: Identity, keypath: String) async -> Bool {
        if requiresOwnerProof(at: keypath, access: "-w--") {
            return await provesOwner(requester)
        }
        let directAccess = await validateAccess("-w--", at: keypath, for: requester)
        if directAccess {
            return true
        }
        return await validateAccess("-w--", at: "chat", for: requester)
    }

    private func isSupportedTriggerPayload(_ payload: ValueType) -> Bool {
        switch payload {
        case .null, .bool, .object:
            return true
        default:
            return false
        }
    }

    private func messagesPayload(for requester: Identity) -> ValueType {
        .list(chatMessageHistory.map { .object(messageObject(for: $0, requester: requester)) })
    }

    private func participantsPayload() -> ValueType {
        .list(sortedParticipants().map { .object($0.objectValue(presentationScopeID: uuid)) })
    }

    private func statePayload(for requester: Identity) async -> Object {
        var state = content.state { messageObject(for: $0, requester: requester) }
        let details: Object = [
            "status": .string(statusSummary()),
            "statusDetail": .object(statusPayloadObject()),
            "participants": participantsPayload(),
            "members": participantsPayload(),
            "audience": .object(await audiencePayload(for: requester)),
            "participantCount": .integer(participantRecords.count),
            "running": .bool(running),
            "composer": .object(composerStatePayload(for: requester)),
            "crypto": .object(cryptoStatePayload(for: requester)),
            "availableFormats": .list(Self.availableFormats.map(ValueType.object))
        ]
        state.merge(details) { _, value in value }
        return state
    }

    private func statusPayloadObject() -> Object {
        var payload: Object = [
            "summary": .string(statusSummary()),
            "topic": .string(topic),
            "messageCount": .integer(chatMessageHistory.count),
            "participantCount": .integer(participantRecords.count),
            "messagesLimit": .integer(messagesLimit),
            "running": .bool(running)
        ]

        if let latestMessage = chatMessageHistory.last {
            let preview = ChatPresentation.preview(for: latestMessage.content)
            payload["latestMessageAt"] = .string(latestMessage.createdAt)
            payload["latestMessagePreview"] = .string(preview)
            payload["latestMessageContentType"] = .string(latestMessage.contentType)
            payload["latestMessageDisplayAt"] = .string(ChatPresentation.absoluteTimestamp(from: latestMessage.createdAt))
            payload["latestMessageRelativeAt"] = .string(ChatPresentation.relativeTimestamp(from: latestMessage.createdAt))
        } else {
            payload["latestMessageAt"] = .null
            payload["latestMessagePreview"] = .null
            payload["latestMessageContentType"] = .null
            payload["latestMessageDisplayAt"] = .null
            payload["latestMessageRelativeAt"] = .null
        }

        return payload
    }

    private func statusSummary() -> String {
        "participants: \(participantRecords.count) · messages: \(chatMessageHistory.count) · topic: \(topic)"
    }

    private func preferredContentCryptoSuite() -> ContentCryptoSuite {
        Self.supportedContentCryptoSuites.first {
            $0.id == Self.contentCryptoPolicy.preferredSuiteID
        } ?? .chatMessageV1
    }

    private func currentMembershipRecipientIDs() -> [String] {
        currentRecipientIdentities().map(\.uuid).sorted()
    }

    private func currentMembershipFingerprintDescriptor() -> ChatMembershipFingerprintDescriptor {
        ChatMembershipFingerprintDescriptor(
            audienceMode: audienceMode.rawValue,
            persistenceMode: encryptedPersistenceMode.rawValue,
            preferredSuiteID: preferredContentCryptoSuite().id,
            recipientIdentityUUIDs: currentMembershipRecipientIDs()
        )
    }

    private func membershipFingerprint(for descriptor: ChatMembershipFingerprintDescriptor) -> String {
        guard let canonicalData = try? CanonicalPayloadEncoder.data(for: descriptor) else {
            return descriptor.recipientIdentityUUIDs.joined(separator: "|")
        }
        return Data(SHA256.hash(data: canonicalData)).map { String(format: "%02x", $0) }.joined()
    }

    private func currentMembershipFingerprintValue() -> String {
        membershipFingerprint(for: currentMembershipFingerprintDescriptor())
    }

    private func currentMembershipCheckpoint(reason: String? = nil, updatedAt: String? = nil) -> ChatRekeyCheckpointRecord {
        let descriptor = currentMembershipFingerprintDescriptor()
        return ChatRekeyCheckpointRecord(
            membershipVersion: membershipVersion,
            fingerprint: membershipFingerprint(for: descriptor),
            recipientIdentityUUIDs: descriptor.recipientIdentityUUIDs,
            audienceMode: descriptor.audienceMode,
            suiteID: descriptor.preferredSuiteID,
            persistenceMode: descriptor.persistenceMode,
            envelopeGeneration: currentEnvelopeGeneration,
            updatedAt: updatedAt ?? Self.timestampString(),
            reason: reason ?? lastMembershipChangeReason ?? "baseline"
        )
    }

    private func initializeMembershipTrackingIfNeeded(reason: String) {
        let now = Self.timestampString()
        if membershipVersion < 1 {
            membershipVersion = 1
        }
        if currentEnvelopeGeneration < 1 {
            currentEnvelopeGeneration = 1
        }
        let fingerprint = currentMembershipFingerprintValue()
        if currentMembershipFingerprint == nil {
            currentMembershipFingerprint = fingerprint
        }
        if lastMembershipChangeAt == nil {
            lastMembershipChangeAt = now
        }
        if lastMembershipChangeReason == nil {
            lastMembershipChangeReason = reason
        }
        if let lastRekeyCheckpoint, currentEnvelopeGeneration < lastRekeyCheckpoint.envelopeGeneration {
            currentEnvelopeGeneration = lastRekeyCheckpoint.envelopeGeneration
        }
        if lastRekeyCheckpoint == nil {
            lastRekeyCheckpoint = currentMembershipCheckpoint(reason: reason, updatedAt: now)
        }
    }

    private func noteAudienceMembershipMutation(reason: String) {
        initializeMembershipTrackingIfNeeded(reason: reason)
        let nextFingerprint = currentMembershipFingerprintValue()
        guard nextFingerprint != currentMembershipFingerprint else { return }
        membershipVersion = max(membershipVersion + 1, 1)
        currentMembershipFingerprint = nextFingerprint
        lastMembershipChangeAt = Self.timestampString()
        lastMembershipChangeReason = reason
    }

    private func isRekeyRequired() -> Bool {
        currentMembershipFingerprintValue() != lastRekeyCheckpoint?.fingerprint
    }

    private func cryptoMembershipPayload() -> Object {
        let descriptor = currentMembershipFingerprintDescriptor()
        let fingerprint = membershipFingerprint(for: descriptor)
        return [
            "membershipVersion": .integer(membershipVersion),
            "fingerprint": .string(fingerprint),
            "envelopeGeneration": .integer(currentEnvelopeGeneration),
            "recipientIdentityUUIDs": .list(descriptor.recipientIdentityUUIDs.map(ValueType.string)),
            "recipientCount": .integer(descriptor.recipientIdentityUUIDs.count),
            "audienceMode": .string(descriptor.audienceMode),
            "audienceModeLabel": .string(audienceMode.label),
            "suiteID": .string(descriptor.preferredSuiteID),
            "persistenceMode": .string(descriptor.persistenceMode),
            "lastMembershipChangeAt": lastMembershipChangeAt.map(ValueType.string) ?? .null,
            "lastMembershipChangeReason": lastMembershipChangeReason.map(ValueType.string) ?? .null
        ]
    }

    private func rekeySummary(rekeyRequired: Bool, currentFingerprint: String) -> String {
        guard rekeyRequired else {
            return "Gjeldende mottakersett matcher siste rekey-checkpoint."
        }
        let lastCheckpointVersion = lastRekeyCheckpoint?.membershipVersion ?? 0
        let targetVersion = membershipVersion
        if let lastFingerprint = lastRekeyCheckpoint?.fingerprint, lastFingerprint != currentFingerprint {
            return "Mottakersettet har endret seg siden membership version \(lastCheckpointVersion). Bekreft rekey før dere bruker neste envelope generation som gjeldende."
        }
        return "Mottakersettet er oppdatert til membership version \(targetVersion), men ingen rekey-checkpoint er satt ennå for neste envelope generation."
    }

    private func cryptoRekeyStatusPayload() -> Object {
        let currentFingerprint = currentMembershipFingerprintValue()
        let rekeyRequired = isRekeyRequired()
        return [
            "rekeyRequired": .bool(rekeyRequired),
            "summary": .string(rekeySummary(rekeyRequired: rekeyRequired, currentFingerprint: currentFingerprint)),
            "membershipVersion": .integer(membershipVersion),
            "currentEnvelopeGeneration": .integer(currentEnvelopeGeneration),
            "currentFingerprint": .string(currentFingerprint),
            "lastRekeyFingerprint": lastRekeyCheckpoint.map { .string($0.fingerprint) } ?? .null,
            "lastRekeyAt": lastRekeyCheckpoint.map { .string($0.updatedAt) } ?? .null,
            "lastRekeyReason": lastRekeyCheckpoint.map { .string($0.reason) } ?? .null,
            "lastRekeyMembershipVersion": lastRekeyCheckpoint.map { .integer($0.membershipVersion) } ?? .null,
            "lastRekeyEnvelopeGeneration": lastRekeyCheckpoint.map { .integer($0.envelopeGeneration) } ?? .null,
            "currentMembership": .object(cryptoMembershipPayload()),
            "lastRekeyCheckpoint": lastRekeyCheckpoint.map { .object($0.objectValue()) } ?? .null
        ]
    }

    private func requestRekey(payload: ValueType) -> Object {
        initializeMembershipTrackingIfNeeded(reason: "requestRekey")
        let payloadObject = objectValue(payload) ?? [:]
        let providedReason = stringValue(payloadObject["reason"]) ??
            stringValue(payloadObject["source"]) ??
            stringValue(payload)
        let currentFingerprint = currentMembershipFingerprintValue()
        let alreadyCurrent = currentFingerprint == lastRekeyCheckpoint?.fingerprint
        let reason = providedReason?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? providedReason!.trimmingCharacters(in: .whitespacesAndNewlines)
            : (alreadyCurrent ? "manualConfirmation" : "membershipChanged")
        if alreadyCurrent == false {
            currentEnvelopeGeneration = max(currentEnvelopeGeneration + 1, 1)
        }
        lastRekeyCheckpoint = currentMembershipCheckpoint(reason: reason)
        invalidateAllPreparedEnvelopeDrafts()
        return [
            "status": .string(alreadyCurrent ? "alreadyCurrent" : "rekeyed"),
            "membershipVersion": .integer(membershipVersion),
            "envelopeGeneration": .integer(currentEnvelopeGeneration),
            "rekeyStatus": .object(cryptoRekeyStatusPayload()),
            "membership": .object(cryptoMembershipPayload())
        ]
    }

    private func cryptoStatePayload(for requester: Identity) -> Object {
        initializeMembershipTrackingIfNeeded(reason: "cryptoState")
        let preferredSuite = preferredContentCryptoSuite()
        let keyProviderAvailable = activeKeyProvider() != nil
        var state: Object = [
            "status": .string(keyProviderAvailable ? "preview-ready" : "bootstrap"),
            "summary": .string(keyProviderAvailable
                ? "Envelope-forberedelse og åpning er tilgjengelig for løste mottakere, men vanlig send-flyt er fortsatt ukryptert."
                : "Crypto policy and suites are declared, but chat payload encryption is not active yet."
            ),
            "encryptionEnabled": .bool(false),
            "bootstrapOnly": .bool(true),
            "envelopePreparationAvailable": .bool(keyProviderAvailable),
            "envelopeOpenAvailable": .bool(keyProviderAvailable),
            "preferredSuiteID": .string(Self.contentCryptoPolicy.preferredSuiteID),
            "preferredSuite": .object(Self.contentCryptoSuiteObject(preferredSuite)),
            "policy": .object(Self.contentCryptoPolicyObject()),
            "supportedSuites": .list(Self.supportedContentCryptoSuites.map { .object(Self.contentCryptoSuiteObject($0)) }),
            "audienceMode": .string(audienceMode.rawValue),
            "audienceModeLabel": .string(audienceMode.label),
            "supportsForwardSecrecy": .bool(preferredSuite.supportsForwardSecrecy),
            "requiresSenderSignature": .bool(preferredSuite.requiresSenderSignature)
        ]
        guard owner.referencesSameSigningIdentity(as: requester) else { return state }
        let recipientCount = currentRecipientIdentities().count
        let rekeyRequired = isRekeyRequired()
        let details: Object = [
            "draftEnvelopeCacheCount": .integer(preparedEnvelopeDraftsByRequester.count),
            "encryptedMessageArchiveCount": .integer(encryptedMessageRecordsByMessageID.count),
            "rekeyRequired": .bool(rekeyRequired),
            "rekeySummary": .string(rekeySummary(rekeyRequired: rekeyRequired, currentFingerprint: currentMembershipFingerprintValue())),
            "membershipVersion": .integer(membershipVersion),
            "currentEnvelopeGeneration": .integer(currentEnvelopeGeneration),
            "lastMembershipChangeAt": lastMembershipChangeAt.map(ValueType.string) ?? .null,
            "lastMembershipChangeReason": lastMembershipChangeReason.map(ValueType.string) ?? .null,
            "lastRekeyAt": lastRekeyCheckpoint.map { .string($0.updatedAt) } ?? .null,
            "persistencePolicy": .object(cryptoPersistencePolicyPayload()),
            "membership": .object(cryptoMembershipPayload()),
            "rekeyStatus": .object(cryptoRekeyStatusPayload()),
            "recipientCount": .integer(recipientCount)
        ]
        state.merge(details) { _, value in value }
        return state
    }

    private func cryptoPersistencePolicyPayload() -> Object {
        [
            "mode": .string(encryptedPersistenceMode.rawValue),
            "modeLabel": .string(encryptedPersistenceMode.label),
            "summary": .string(encryptedPersistenceMode.summary),
            "archivesSentEncryptedCompanions": .bool(encryptedPersistenceMode.archivesSentEncryptedCompanions),
            "draftEnvelopeCacheCount": .integer(preparedEnvelopeDraftsByRequester.count),
            "encryptedMessageArchiveCount": .integer(encryptedMessageRecordsByMessageID.count)
        ]
    }

    private func composerStatePayload(for requester: Identity) -> Object {
        let currentDraft = draft(for: requester)
        let body = currentDraft.body
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let characterCount = body.count
        let lineCount: Int = {
            guard body.isEmpty == false else { return 0 }
            return body.components(separatedBy: .newlines).count
        }()
        let contentType = ChatContent.normalizedContentType(from: currentDraft.contentType)
        let isMarkdown = ChatPresentation.isMarkdown(contentType: contentType)
        let previewText = trimmed.isEmpty
            ? "_Start å skrive for å se forhåndsvisning her._"
            : ChatPresentation.richTextContent(from: body, contentType: contentType)

        return [
            "id": .string("compose-\(requester.uuid)"),
            "body": .string(body),
            "contentType": .string(contentType),
            "formatLabel": .string(ChatPresentation.formatLabel(for: contentType)),
            "formatDescription": .string(ChatPresentation.formatDescription(for: contentType)),
            "helperText": .string(ChatPresentation.composerHelperText(for: contentType)),
            "placeholder": .string("Skriv melding. Velg markdown hvis du vil bruke formattering som **fet**, lister eller lenker."),
            "previewRichText": .string(previewText),
            "previewSummary": .string(trimmed.isEmpty ? "Ingen melding ennå" : ChatPresentation.preview(for: body)),
            "characterCount": .integer(characterCount),
            "characterCountLabel": .string(ChatPresentation.characterCountLabel(characterCount)),
            "lineCount": .integer(lineCount),
            "lineCountLabel": .string(ChatPresentation.lineCountLabel(lineCount)),
            "isEmpty": .bool(trimmed.isEmpty),
            "isMarkdown": .bool(isMarkdown),
            "sendHint": .string(ChatPresentation.composerSendHint(isEmpty: trimmed.isEmpty, contentType: contentType))
        ]
    }

    private func draft(for requester: Identity) -> ChatComposerDraft {
        composerDraftsByRequester[requester.uuid] ?? .empty
    }

    private func setDraftBody(_ body: String, requester: Identity) {
        var current = draft(for: requester)
        current.body = body
        composerDraftsByRequester[requester.uuid] = current
        clearPreparedEnvelopeDraft(for: requester)
    }

    private func setDraftContentType(_ contentType: String, requester: Identity) {
        var current = draft(for: requester)
        current.contentType = ChatContent.normalizedContentType(from: contentType)
        composerDraftsByRequester[requester.uuid] = current
        clearPreparedEnvelopeDraft(for: requester)
    }

    private func clearDraft(for requester: Identity, keepContentType: Bool) {
        let current = draft(for: requester)
        composerDraftsByRequester[requester.uuid] = ChatComposerDraft(
            body: "",
            contentType: keepContentType ? current.contentType : Self.defaultContentType
        )
        clearPreparedEnvelopeDraft(for: requester)
    }

    private func observeParticipant(requester: Identity, action: String, incrementMessageCount: Bool = false) -> ParticipantUpdate {
        participantIdentitiesByUUID[requester.uuid] = requester
        let now = Self.timestampString()
        var record = participantRecords[requester.uuid] ?? ChatParticipantRecord(
            id: requester.uuid,
            displayName: requester.displayName,
            joinedAt: now,
            lastSeenAt: now,
            messageCount: 0,
            lastAction: action,
            presence: "present"
        )

        let hadExistingRecord = participantRecords[requester.uuid] != nil
        let displayNameChanged = record.displayName != requester.displayName

        record.displayName = requester.displayName
        record.lastSeenAt = now
        record.lastAction = action
        record.presence = incrementMessageCount ? "messaging" : "present"
        if incrementMessageCount {
            record.messageCount += 1
        }

        participantRecords[requester.uuid] = record
        if hadExistingRecord == false {
            noteAudienceMembershipMutation(reason: "contextMemberJoined")
        }
        return ParticipantUpdate(
            record: record,
            shouldPublish: !hadExistingRecord || incrementMessageCount || displayNameChanged
        )
    }

    private func activeKeyProvider() -> IdentityKeyRoleProviderProtocol? {
        if let provider = owner.identityVault as? IdentityKeyRoleProviderProtocol {
            return provider
        }
        if let provider = CellBase.defaultIdentityVault as? IdentityKeyRoleProviderProtocol {
            return provider
        }
        return nil
    }

    private func audiencePayload(for requester: Identity) async -> Object {
        let members = await authorizationMembers()
        return readAdmissionFactState { audienceSnapshot(for: requester, members: members) }
    }

    private func audienceSnapshot(for requester: Identity, members: [Identity]) -> Object {
        guard owner.referencesSameSigningIdentity(as: requester) else {
            let inheritedRecipients = [owner] + members
            return [
                "mode": .string(audienceMode.rawValue),
                "inheritedRecipients": .list(contextAudienceRecipientObjects(inheritedRecipients)),
                "groupPresentation": .object(ChatPresentation.groupPresentation(
                    members: inheritedRecipients.map { (participantID: $0.uuid, displayName: $0.displayName) },
                    scopeID: uuid, excludingParticipantID: requester.uuid
                ))
            ]
        }
        let resolvedRecipients = currentRecipientIdentities()
        let invitationRecords = sortedInvitationRecords()
        let inheritedRecipients = contextRecipientIdentities()
        let invitations = invitationObjects(members: members)
        let acceptedInviteCount = invitationRecords.filter { $0.status == .accepted }.count
        let pendingInviteCount = invitations.filter { objectValue($0)?["status"] == .string("pending") }.count
        let declinedInviteCount = invitationRecords.filter { $0.status == .declined }.count
        let revokedInviteCount = invitationRecords.filter { $0.status == .revoked }.count

        return [
            "mode": .string(audienceMode.rawValue),
            "modeLabel": .string(audienceMode.label),
            "summary": .string(audienceMode.summary),
            "inheritedRecipients": .list(contextAudienceRecipientObjects()),
            "invitedRecipients": .list(invitedAudienceRecipientObjects()),
            "resolvedRecipients": .list(resolvedAudienceRecipientObjects()),
            "groupPresentation": .object(ChatPresentation.groupPresentation(
                members: resolvedRecipients.map { (participantID: $0.uuid, displayName: $0.displayName) },
                scopeID: uuid,
                excludingParticipantID: requester.uuid
            )),
            "invitations": .list(invitations),
            "invitationLedgerCount": .integer(invitationArtifactLedgerByInvitationID.count),
            "inheritedCount": .integer(max(inheritedRecipients.count - 1, 0)),
            "invitedCount": .integer(acceptedInviteCount),
            "resolvedCount": .integer(resolvedRecipients.count),
            "invitationCount": .integer(invitations.count),
            "pendingInviteCount": .integer(pendingInviteCount),
            "acceptedInviteCount": .integer(acceptedInviteCount),
            "declinedInviteCount": .integer(declinedInviteCount),
            "revokedInviteCount": .integer(revokedInviteCount),
            "supportsContextMembers": .bool(true),
            "supportsExplicitInvites": .bool(true),
            "defaultForEmbeddedComponent": .string(ChatAudienceMode.hybrid.rawValue),
            "assistantHint": .string("AI kan foreslå audience.mode og invitees, men brukeren bør bekrefte før invitasjoner sendes eller aksepteres.")
        ]
    }

    private func contextRecipientIdentities() -> [Identity] {
        var ordered: [Identity] = [owner]
        let knownParticipants = participantIdentitiesByUUID.values.sorted {
            $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
        ordered.append(contentsOf: knownParticipants)
        return deduplicatedIdentities(from: ordered)
    }

    private func invitedRecipientIdentities() -> [Identity] {
        let invited = readAdmissionFactState { acceptedRecipients.values }.sorted {
            $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
        return deduplicatedIdentities(from: [owner] + invited)
    }

    private func sortedInvitationRecords() -> [ChatInvitationRecord] {
        readAdmissionFactState {
            deliveryReceipts.values.filter { receipt in
                receipt.status == .revoked || receipt.status == .declined || currentDecision(receipt) != nil ||
                    (receipt.groupID == nil && hasStoredAgreement(for: receipt.identity))
            }
        }.sorted { lhs, rhs in
            if lhs.status != rhs.status {
                return lhs.status.rawValue < rhs.status.rawValue
            }
            return lhs.identity.displayName.localizedCaseInsensitiveCompare(rhs.identity.displayName) == .orderedAscending
        }
    }

    private func deduplicatedIdentities(from identities: [Identity]) -> [Identity] {
        var deduplicated: [Identity] = []
        var seen = Set<String>()
        for identity in identities where seen.insert(identity.uuid).inserted {
            deduplicated.append(identity)
        }
        return deduplicated
    }

    private func currentRecipientIdentities(preferredIDs: [String]? = nil) -> [Identity] {
        let resolvedRecipients: [Identity]
        switch audienceMode {
        case .contextMembers:
            resolvedRecipients = contextRecipientIdentities()
        case .invitedIdentities:
            resolvedRecipients = invitedRecipientIdentities()
        case .hybrid:
            resolvedRecipients = deduplicatedIdentities(from: contextRecipientIdentities() + invitedRecipientIdentities())
        }

        guard let preferredIDs, preferredIDs.isEmpty == false else {
            return resolvedRecipients
        }

        let filtered = resolvedRecipients.filter { preferredIDs.contains($0.uuid) || $0.uuid == owner.uuid }
        return filtered.isEmpty ? [owner] : filtered
    }

    private func audienceRecipientObject(_ identity: Identity, source: String) -> ValueType {
        .object([
            "identityUUID": .string(identity.uuid),
            "displayName": .string(identity.displayName),
            "presentation": .object(ChatPresentation.participantPresentation(
                displayName: identity.displayName,
                scopeID: uuid,
                participantID: identity.uuid
            )),
            "source": .string(source),
            "isOwner": .bool(identity.uuid == owner.uuid),
            "hasKeyAgreementKey": .bool(identity.publicKeyAgreementSecureKey != nil),
            "hasSigningKey": .bool(identity.publicSecureKey != nil)
        ])
    }

    private func contextAudienceRecipientObjects(_ identities: [Identity]? = nil) -> [ValueType] {
        (identities ?? contextRecipientIdentities()).map { identity in
            audienceRecipientObject(identity, source: identity.uuid == owner.uuid ? "owner" : "context")
        }
    }

    private func invitedAudienceRecipientObjects() -> [ValueType] {
        invitedRecipientIdentities().map { identity in
            audienceRecipientObject(identity, source: identity.uuid == owner.uuid ? "owner" : "invited")
        }
    }

    private func resolvedAudienceRecipientObjects() -> [ValueType] {
        let contextIDs = Set(contextRecipientIdentities().map(\.uuid))
        let invitedIDs = Set(invitedRecipientIdentities().map(\.uuid))
        return currentRecipientIdentities().map { identity in
            let source: String
            if identity.uuid == owner.uuid {
                source = "owner"
            } else if contextIDs.contains(identity.uuid) && invitedIDs.contains(identity.uuid) {
                source = "hybrid"
            } else if invitedIDs.contains(identity.uuid) {
                source = "invited"
            } else {
                source = "context"
            }
            return audienceRecipientObject(identity, source: source)
        }
    }

    private func invitationObjects(members: [Identity]) -> [ValueType] {
        readAdmissionFactState {
            let receipts = sortedInvitationRecords()
            let represented = Set(receipts.compactMap(\.groupID))
            let other = localGroupInvitations.filter { !represented.contains($0.id) }
            let rows: [ValueType] = receipts.map { receipt in
                var row = receipt.objectValue()
                if let decision = currentDecision(receipt) {
                    row["groupID"] = .string(decision.id)
                    row["signingKeyFingerprint"] = .string(decision.signingKeyFingerprint)
                }
                return .object(row)
            }
            return rows + other.map { decision in
                // A different key can occupy the UUID's single chat-v1 delivery slot.
                let displacedMember = deliveryReceipts[decision.subjectUUID] != nil && members.contains {
                    $0.uuid == decision.subjectUUID && $0.signingPublicKeyFingerprint == decision.signingKeyFingerprint
                }
                return .object(["identityUUID": .string(decision.subjectUUID), "groupID": .string(decision.id),
                                "signingKeyFingerprint": .string(decision.signingKeyFingerprint),
                                "status": .string(displacedMember ? "member" : "pending")])
            }
        }
    }

    private func invitationArtifactLedgerObjects() -> [ValueType] {
        readAdmissionFactState { invitationArtifactLedgerByInvitationID.values }.sorted { lhs, rhs in
            if lhs.lastUpdatedAt != rhs.lastUpdatedAt {
                return lhs.lastUpdatedAt > rhs.lastUpdatedAt
            }
            return lhs.invitationID.localizedCaseInsensitiveCompare(rhs.invitationID) == .orderedAscending
        }.map { .object(invitationArtifactLedgerObject($0)) }
    }

    private func invitationArtifactObjects() -> [ValueType] {
        sortedInvitationRecords().compactMap { record in
            guard let artifact = record.artifact,
                  invitationArtifactInspectionState(for: artifact, currentRecord: record) == .issued else {
                return nil
            }
            return .object(Self.invitationArtifactObject(artifact))
        }
    }

    private enum RegistryAccess { case owner, invitee }

    private func registryAccess(_ artifact: ChatInvitationArtifact, requester: Identity) async -> RegistryAccess? {
        let presented = requester.publicIdentitySnapshot()
        if owner.referencesSameSigningIdentity(as: presented) {
            guard await verifyRequesterIdentityControl(requester) else { return nil }
            return presented.referencesSameSigningIdentity(as: requester) ? .owner : nil
        }
        let invited = ChatInvitationProofUtility.identity(from: artifact.invitedIdentity)
        guard !agreementTemplate.conditions.isEmpty, artifact.chatCellUUID == uuid,
              owner.referencesSameSigningIdentity(as: ChatInvitationProofUtility.identity(from: artifact.inviterIdentity)),
              invited.referencesSameSigningIdentity(as: presented),
              Self.hasValidSignature(artifact),
              await verifyRequesterIdentityControl(requester),
              invited.referencesSameSigningIdentity(as: requester) else { return nil }
        // An old invitation cannot disclose a replacement key's record.
        return readAdmissionFactState {
            guard let record = deliveryReceipts[invited.uuid],
                  record.identity.referencesSameSigningIdentity(as: invited),
                  record.artifact?.invitationID == artifact.invitationID,
                  currentDecision(record) != nil else { return nil }
            return .invitee
        }
    }

    // Signature validity and expiry are independent, including for old invitations.
    private static func hasValidSignature(_ artifact: ChatInvitationArtifact) -> Bool {
        guard let proof = artifact.proof, let signature = proof.signature,
              proof.type == "signature", proof.byIdentityUUID == artifact.inviterIdentity.uuid,
              proof.algorithm == artifact.inviterIdentity.algorithm, proof.curveType == artifact.inviterIdentity.curveType,
              let data = try? artifact.canonicalPayloadData() else { return false }
        return IdentityPublicKeySignatureVerifier.verify(signature: signature, messageData: data,
                                                          descriptor: artifact.inviterIdentity)
    }

    private func inspectInvitationArtifact(payload: ValueType, requester: Identity) async -> ValueType {
        guard let artifact = invitationArtifactValue(from: payload) else {
            return .string("error: invalid invitation artifact payload")
        }
        guard await registryAccess(artifact, requester: requester) != nil else {
            return .object(["signatureValid": .bool(Self.hasValidSignature(artifact)),
                            "expired": .bool(ChatInvitationProofUtility.isExpired(artifact.expiresAt))])
        }
        return readAdmissionFactState { .object(invitationArtifactInspectionObject(for: artifact)) }
    }

    // The key ID alone need not distinguish two keys under one UUID.
    // Both lists are produced in the order passed to sealForRecipients.
    private func matchesWrappedKeys(_ recipients: [IdentityRolePublicKeyDescriptor],
                                    in envelope: EncryptedContentEnvelope) -> Bool {
        recipients.elementsEqual(envelope.header.recipientKeys, by: { descriptor, wrapped in
            descriptor.identityUUID == wrapped.recipientIdentityUUID && descriptor.keyID == wrapped.recipientKeyID
        })
    }

    private func matchesRecipient(_ identity: Identity, descriptor: IdentityRolePublicKeyDescriptor,
                                  fingerprint: String) -> Bool {
        identity.uuid == descriptor.identityUUID && identity.signingPublicKeyFingerprint == fingerprint &&
            identity.publicKeyAgreementSecureKey?.compressedKey == descriptor.publicKey
    }

    // A restored draft can predate membership checks, or a contract can
    // expire without a delivery event. Validate both lists before reuse.
    private func usableDraft(for requester: Identity) async -> PreparedEnvelopeDraftRecord? {
        guard let record = preparedEnvelopeDraftsByRequester[requester.uuid],
              let fingerprints = record.recipientSigningFingerprints,
              fingerprints.count == record.recipients.count,
              matchesWrappedKeys(record.recipients, in: record.envelope) else { return nil }
        let allowed = await draftRecipients(for: requester, preferredIDs: nil)
        var includesSender = false
        for index in record.recipients.indices {
            let descriptor = record.recipients[index]
            guard let recipient = allowed.first(where: {
                matchesRecipient($0, descriptor: descriptor, fingerprint: fingerprints[index])
            }) else { return nil }
            if recipient.referencesSameSigningIdentity(as: requester) { includesSender = true }
        }
        return includesSender ? record : nil
    }

    private func preparedEnvelopeDraftValue(for requester: Identity) async -> ValueType {
        guard let record = await usableDraft(for: requester) else {
            return .null
        }
        return .object(Self.preparedEnvelopeDraftObject(record))
    }

    private func isRecipient(_ identity: Identity, of record: PersistedEncryptedMessageRecord) -> Bool {
        guard let fingerprints = record.recipientSigningFingerprints,
              fingerprints.count == record.recipients.count,
              matchesWrappedKeys(record.recipients, in: record.envelope) else { return false }
        return record.recipients.indices.contains { index in
            matchesRecipient(identity, descriptor: record.recipients[index], fingerprint: fingerprints[index])
        }
    }

    private func persistedEncryptedMessageObjects(for requester: Identity) async -> [ValueType] {
        let isOwner = owner.referencesSameSigningIdentity(as: requester)
        let reader: Identity
        if isOwner {
            reader = owner
        } else {
            let members = await authorizationMembers()
            guard let member = members.first(where: { $0.referencesSameSigningIdentity(as: requester) }),
                  member.publicKeyAgreementSecureKey?.compressedKey == requester.publicKeyAgreementSecureKey?.compressedKey
            else { return [] }
            reader = member
        }
        // Keep the authenticated header intact for decryption. Never return
        // another recipient's archive on the strength of a UUID alone.
        return sortedPersistedEncryptedMessageRecords().compactMap { record in
            guard isOwner || isRecipient(reader, of: record) else { return nil }
            return .object(Self.persistedEncryptedMessageObject(record))
        }
    }

    private func storePreparedEnvelopeDraft(
        for requester: Identity,
        sender: Identity,
        contentType: String,
        recipients: [IdentityRolePublicKeyDescriptor],
        recipientSigningFingerprints: [String],
        envelope: EncryptedContentEnvelope
    ) {
        preparedEnvelopeDraftsByRequester[requester.uuid] = PreparedEnvelopeDraftRecord(
            senderIdentityUUID: sender.uuid,
            senderDisplayName: sender.displayName,
            contentType: contentType,
            recipients: recipients,
            recipientSigningFingerprints: recipientSigningFingerprints,
            envelope: envelope,
            updatedAt: Self.timestampString()
        )
    }

    private func clearPreparedEnvelopeDraft(for requester: Identity) {
        preparedEnvelopeDraftsByRequester.removeValue(forKey: requester.uuid)
    }

    private func invalidateAllPreparedEnvelopeDrafts() {
        preparedEnvelopeDraftsByRequester.removeAll()
    }

    private func sortedPersistedEncryptedMessageRecords() -> [PersistedEncryptedMessageRecord] {
        encryptedMessageRecordsByMessageID.values.sorted { lhs, rhs in
            if lhs.persistedAt != rhs.persistedAt {
                return lhs.persistedAt > rhs.persistedAt
            }
            return lhs.messageID.localizedCaseInsensitiveCompare(rhs.messageID) == .orderedAscending
        }
    }

    private func messageObject(for message: ChatMessage, requester: Identity? = nil) -> Object {
        var object = message.messageObject(presentationScopeID: uuid)
        if let encryptedRecord = encryptedMessageRecordsByMessageID[message.id] {
            object["cryptoState"] = .string("encryptedCompanionAvailable")
            object["encryptedCompanionAvailable"] = .bool(true)
            var summary = Self.persistedEncryptedMessageSummaryObject(encryptedRecord)
            // Shared Flow and member history expose no recipient audit trail.
            // The required count is the number of recipients shown here.
            if requester.map({ owner.referencesSameSigningIdentity(as: $0) }) != true {
                summary["recipientCount"] = .integer(0)
                summary["lastOpenRecipientUUID"] = .null
                summary["lastOpenError"] = .null
            }
            object["crypto"] = .object(summary)
        } else {
            object["cryptoState"] = .string("plaintextOnly")
            object["encryptedCompanionAvailable"] = .bool(false)
            object["crypto"] = .object([
                "state": .string("plaintextOnly"),
                "openStatus": .string("notApplicable"),
                "recipientCount": .integer(0),
                "source": .null,
                "persistedAt": .null,
                "lastOpenedAt": .null,
                "lastOpenRecipientUUID": .null,
                "senderVerified": .null,
                "lastOpenError": .null
            ])
        }
        return object
    }

    private func cryptoRecipientObjects(for requester: Identity) async -> [ValueType] {
        guard let provider = activeKeyProvider() else { return [] }
        let recipients = currentRecipientIdentities(preferredIDs: [requester.uuid] + currentRecipientIdentities().map(\.uuid))
        guard let descriptors = try? await ContentCryptoEnvelopeUtility.recipientDescriptors(
            for: recipients,
            provider: provider
        ) else {
            return []
        }
        return descriptors.map { .object(Self.recipientDescriptorObject($0)) }
    }

    private func draftRecipients(for requester: Identity, preferredIDs: [String]?) async -> [Identity] {
        // Audience modes describe the owner's delivery views. Only verified
        // contracts supply envelope keys, even for an explicit selection.
        let members = await authorizationMembers()
        guard owner.referencesSameSigningIdentity(as: requester) ||
                members.contains(where: { $0.referencesSameSigningIdentity(as: requester) }) else { return [] }
        return [owner] + members.filter {
            !$0.referencesSameSigningIdentity(as: owner) &&
                ($0.referencesSameSigningIdentity(as: requester) || (preferredIDs?.contains($0.uuid) ?? true))
        }
    }

    private func prepareDraftEnvelope(payload: ValueType, requester: Identity) async -> ValueType? {
        guard let provider = activeKeyProvider() else {
            return .string("error: crypto key provider unavailable")
        }
        initializeMembershipTrackingIfNeeded(reason: "prepareDraftEnvelope")

        let directBody: String?
        if case let .string(value) = payload {
            directBody = value
        } else {
            directBody = nil
        }
        let requestedBody = directBody ??
            stringValue(objectValue(payload)?["content"]) ??
            stringValue(objectValue(payload)?["body"]) ??
            stringValue(objectValue(payload)?["text"])
        let contentTypeOverride = ChatContent.normalizedContentType(
            from: stringValue(objectValue(payload)?["contentType"]) ?? stringValue(objectValue(payload)?["format"])
        )
        let recipientIDs = stringListValue(objectValue(payload)?["recipientIDs"])

        let draftBody = requestedBody ?? draft(for: requester).body
        let trimmedBody = draftBody.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedBody.isEmpty == false else {
            return .string("error: empty composer body")
        }

        let contentType = requestedBody == nil ? ChatContent.normalizedContentType(from: draft(for: requester).contentType) : contentTypeOverride
        let recipientVersion = membershipVersion
        let recipients = await draftRecipients(for: requester, preferredIDs: recipientIDs)
        let fingerprints = recipients.compactMap(\.signingPublicKeyFingerprint)
        guard !recipients.isEmpty, fingerprints.count == recipients.count else { return .string("denied") }
        let suite = Self.supportedContentCryptoSuites.first ?? .chatMessageV1

        do {
            let envelope = try await ContentCryptoEnvelopeUtility.sealForRecipients(
                plaintext: Data(trimmedBody.utf8),
                sender: requester,
                recipients: recipients,
                provider: provider,
                suite: suite,
                associatedDataContext: "chat:\(topic):\(contentType)",
                envelopeGeneration: currentEnvelopeGeneration
            )

            let recipientDescriptors = try await ContentCryptoEnvelopeUtility.recipientDescriptors(
                for: recipients,
                provider: provider
            )
            let current = await draftRecipients(for: requester, preferredIDs: recipientIDs)
            guard recipientVersion == membershipVersion, recipientDescriptors.count == recipients.count,
                  matchesWrappedKeys(recipientDescriptors, in: envelope),
                  recipients.indices.allSatisfy({ index in
                      matchesRecipient(recipients[index], descriptor: recipientDescriptors[index], fingerprint: fingerprints[index])
                  }),
                  current.elementsEqual(recipients, by: { lhs, rhs in
                      lhs.referencesSameSigningIdentity(as: rhs) &&
                          lhs.publicKeyAgreementSecureKey?.compressedKey == rhs.publicKeyAgreementSecureKey?.compressedKey
                  }) else { return .string("error: recipients changed") }
            storePreparedEnvelopeDraft(
                for: requester,
                sender: requester,
                contentType: contentType,
                recipients: recipientDescriptors,
                recipientSigningFingerprints: fingerprints,
                envelope: envelope
            )

            return .object([
                "status": .string("prepared"),
                "senderIdentityUUID": .string(requester.uuid),
                "senderDisplayName": .string(requester.displayName),
                "contentType": .string(contentType),
                "recipientCount": .integer(recipients.count),
                "recipients": .list(recipientDescriptors.map { .object(Self.recipientDescriptorObject($0)) }),
                "envelopeGeneration": envelope.header.envelopeGeneration.map(ValueType.integer) ?? .null,
                "header": .object(Self.encryptedEnvelopeHeaderObject(envelope.header)),
                "combinedCiphertextBase64": .string(envelope.combinedCiphertext.base64EncodedString()),
                "senderSignatureBase64": envelope.senderSignature.map { .string($0.base64EncodedString()) } ?? .null,
                "updatedAt": .string(Self.timestampString())
            ])
        } catch {
            return .string("error: \(error)")
        }
    }

    private func openEnvelope(payload: ValueType, requester: Identity) async -> ValueType? {
        guard let provider = activeKeyProvider() else {
            return .string("error: crypto key provider unavailable")
        }
        guard let envelope = envelopeValue(from: payload) else {
            return .string("error: invalid encrypted envelope payload")
        }

        let payloadObject = objectValue(payload) ?? [:]
        let messageID = stringValue(payloadObject["messageID"])
        // Never probe the delivery register on a member's behalf.
        let isOwner = owner.referencesSameSigningIdentity(as: requester)
        let members: [Identity] = isOwner ? [] : await authorizationMembers()
        func envelopeIdentity(_ id: String) -> Identity? {
            if isOwner { return resolveIdentity(explicitUUID: id) }
            if id == owner.uuid { return owner }
            if id == requester.uuid, let member = members.first(where: { $0.referencesSameSigningIdentity(as: requester) }) {
                return member
            }
            return members.first { $0.uuid == id } ?? participantIdentitiesByUUID[id]
        }
        let recipient: Identity
        if let directRecipient = payloadObject["recipientIdentity"] {
            guard let resolvedRecipient = identityValue(directRecipient) else {
                return .string("error: invalid recipient identity")
            }
            recipient = resolvedRecipient
        } else if let explicitRecipientUUID = stringValue(payloadObject["recipientIdentityUUID"]) {
            guard let resolvedRecipient = envelopeIdentity(explicitRecipientUUID) else {
                return .string("error: unknown recipient identity")
            }
            recipient = resolvedRecipient
        } else {
            recipient = requester
        }
        guard identitiesReferenceSame(recipient, requester),
              let recipientKeyAgreement = recipient.publicKeyAgreementSecureKey?.compressedKey,
              let requesterKeyAgreement = requester.publicKeyAgreementSecureKey?.compressedKey,
              recipientKeyAgreement == requesterKeyAgreement,
              await checkIdentityOrigin(requester, against: recipient) else {
            return .string("denied: recipient must match the proved requester identity")
        }
        let sender = identityValue(payloadObject["senderIdentity"]) ??
            stringValue(payloadObject["senderIdentityUUID"]).flatMap(envelopeIdentity)

        do {
            let opened = try await ContentCryptoEnvelopeUtility.open(
                envelope: envelope,
                recipient: recipient,
                sender: sender,
                provider: provider
            )
            let plaintextString = String(data: opened.plaintext, encoding: .utf8)
            let parsedContext = parsedAssociatedDataContext(opened.associatedDataContext)
            var response: Object = [
                "status": .string("opened"),
                "recipientIdentityUUID": .string(opened.recipientIdentityUUID),
                "recipientKeyID": .string(opened.recipientKeyID),
                "senderVerified": .bool(opened.senderVerified),
                "suiteID": .string(opened.suiteID),
                "envelopeGeneration": opened.envelopeGeneration.map(ValueType.integer) ?? .null,
                "plaintextBase64": .string(opened.plaintext.base64EncodedString())
            ]
            response["senderIdentityUUID"] = sender.map { ValueType.string($0.uuid) } ?? .null
            response["associatedDataContext"] = opened.associatedDataContext.map(ValueType.string) ?? .null
            response["contentType"] = parsedContext.contentType.map(ValueType.string) ?? .null
            response["topic"] = parsedContext.topic.map(ValueType.string) ?? .null
            response["plaintext"] = plaintextString.map(ValueType.string) ?? .null
            if let messageID {
                markEncryptedMessageOpenSuccess(
                    messageID: messageID,
                    recipientUUID: opened.recipientIdentityUUID,
                    senderVerified: opened.senderVerified
                )
            }
            return .object(response)
        } catch {
            if let messageID {
                markEncryptedMessageOpenFailure(messageID: messageID, recipientUUID: recipient.uuid, error: error)
            }
            return .string("error: \(error)")
        }
    }

    private func generateInvitationArtifacts(from payload: ValueType, requester: Identity) async -> ValueType? {
        let eligibleInvitationIDs = readAdmissionFactState {
            Set(
                deliveryReceipts.compactMap { identityUUID, record in
                    record.status == .revoked ? nil : identityUUID
                }
            )
        }
        let idsToGenerate: Set<String>
        switch invitationTargetSelection(from: payload, allowBooleanTrigger: true) {
        case .all:
            idsToGenerate = eligibleInvitationIDs
        case .selected(let targetUUIDs):
            guard targetUUIDs.isSubset(of: eligibleInvitationIDs) else {
                return .string("error: invitation targets must all reference eligible invitation records")
            }
            idsToGenerate = targetUUIDs
        case .invalid:
            return .string("error: invalid invitation target payload")
        }
        let createdAt = Self.timestampString()
        let expiresAt = Self.timestampString(Date().addingTimeInterval(60 * 60 * 24 * 7))
        // Use the precision of the actual signed timestamp.
        guard let deadline = Self.timestampFormatter.date(from: expiresAt) else {
            return .string("error: invalid invitation deadline")
        }
        var artifacts = [ValueType]()

        for id in idsToGenerate {
            let pending = await withAdmissionFactChanges { _ -> ChatInvitationRecord? in
                guard let record = deliveryReceipts[id], record.status != .revoked,
                      record.status == .declined || currentDecision(record) != nil else { return nil }
                if let artifact = record.artifact,
                   invitationArtifactInspectionState(for: artifact, currentRecord: record) == .issued {
                    syncInvitationArtifactLedger(for: artifact, record: record, stateOverride: .issued, at: record.updatedAt)
                    artifacts.append(.object(Self.invitationArtifactObject(artifact)))
                    return nil
                }
                return record
            }
            guard var record = pending else { continue }

            let originalStatus = record.status
            let originalID = record.groupID
            if originalStatus == .declined {
                guard let decision = try? await invite(record.identity, expiresAt: deadline, requester: requester) else {
                    return .string("denied")
                }
                record.groupID = decision.id
                record.status = .pending
            }
            guard let decision = currentDecision(record) else { continue }

            let priorArtifact = record.artifact
            let priorInvitationID = priorArtifact?.invitationID
            do {
                let artifact = try await ChatInvitationProofUtility.generateInvitationArtifact(
                    chatCellUUID: uuid,
                    topic: topic,
                    audienceMode: audienceMode.rawValue,
                    suiteID: Self.contentCryptoPolicy.preferredSuiteID,
                    persistenceMode: encryptedPersistenceMode.rawValue,
                    inviter: owner,
                    invited: record.identity,
                    invitationID: UUID().uuidString,
                    createdAt: createdAt,
                    expiresAt: expiresAt
                )
                try await commitInvitationDelivery(decision, expiresAt: deadline, requester: requester) { report in
                    // Signing suspended. Never overwrite a removal, revocation or
                    // replacement that happened while the signer was busy.
                    guard let current = deliveryReceipts[id],
                          current.status == originalStatus, current.groupID == originalID,
                          currentDecision(record) != nil,
                          current.identity.referencesSameSigningIdentity(as: record.identity),
                          current.artifact?.invitationID == priorInvitationID,
                          current.acceptance?.acceptanceID == record.acceptance?.acceptanceID else { return false }
                    record.artifact = artifact
                    record.acceptance = nil
                    record.updatedAt = createdAt
                    deliveryReceipts[id] = record
                    if let priorInvitationID {
                        invitationConsumptionRecordsByInvitationID.removeValue(forKey: priorInvitationID)
                    }
                    if let priorArtifact {
                        syncInvitationArtifactLedger(
                            for: priorArtifact,
                            record: record,
                            stateOverride: .superseded,
                            at: createdAt,
                            supersededByInvitationID: artifact.invitationID
                        )
                    }
                    syncInvitationArtifactLedger(for: artifact, record: record, stateOverride: .issued, at: createdAt)
                    artifacts.append(.object(Self.invitationArtifactObject(artifact)))
                    if current.acceptance != nil, let handle = acceptanceHandle {
                        report(ChatAdmissionCondition.invitationAccepted.rawValue, current.identity, handle)
                    }
                    return true
                }
            } catch {
                return .string("error: \(error)")
            }
        }

        return .list(artifacts)
    }

    private func generateInvitationAcceptance(payload: ValueType, requester: Identity) async -> ValueType? {
        guard let artifact = invitationArtifactValue(from: payload) else {
            return .string("error: invalid invitation artifact payload")
        }
        guard ChatInvitationProofUtility.identity(from: artifact.invitedIdentity)
            .referencesSameSigningIdentity(as: requester) else {
            return .string("error: requester does not match invited identity")
        }

        do {
            let acceptance = try await ChatInvitationProofUtility.generateAcceptance(
                for: artifact,
                invitee: requester,
                createdAt: Self.timestampString()
            )
            return .object(Self.invitationAcceptanceObject(acceptance))
        } catch {
            return .string("error: \(error)")
        }
    }

    /// Conditions a chat owner can put in the chat's Agreement. Each is a
    /// LookupCondition on the chat itself, so the host signs the contract when
    /// the requester meets it, and access ends as soon as it stops holding.
    public enum ChatAdmissionCondition: String, CaseIterable, Sendable {
        /// The requester presented a signed acceptance of a current, unrevoked invitation.
        case invitationAccepted
        /// Legacy spelling for group admission and subsequent contract checks.
        case member

        public var keypath: String { "audience.admission.\(rawValue)" }

        public var lookupCondition: LookupCondition {
            LookupCondition(keypath: "target.\(keypath)", expectedValue: .bool(true))
        }
    }

    public func applyAdmissionConditions(_ conditions: [ChatAdmissionCondition], requester: Identity) async throws {
        try await setAdmissionFacts(conditions.map(\.rawValue), requester: requester)
    }

    private func currentDecision(_ record: ChatInvitationRecord) -> GroupInvitation? {
        guard let id = record.groupID, let key = record.identity.signingPublicKeyFingerprint else { return nil }
        return localGroupInvitations.first {
            $0.id == id && $0.matches(cell: uuid, uuid: record.identity.uuid, fingerprint: key)
        }
    }

    private func liveInvitation(for subject: VerifiedAdmissionSubject) -> GroupInvitation? {
        localGroupInvitations.first {
            $0.matches(cell: uuid, uuid: subject.uuid, fingerprint: subject.signingKeyFingerprint)
                && $0.permitsAdmission(at: authorizationClock())
        }
    }

    private func hasSignedAcceptance(for subject: VerifiedAdmissionSubject) throws -> Bool {
        var candidate = deliveryReceipts[subject.uuid]
        let established = subject.checkingInstalledContract || subject.renewingInstalledContract
        if established, candidate.map({ subject.matches($0.identity) }) != true {
            candidate = invitationConsumptionRecordsByInvitationID.values.compactMap(\.priorDelivery).first {
                subject.matches($0.identity) && ($0.groupID == nil || currentDecision($0) != nil)
            }
        }
        guard let receipt = candidate, subject.matches(receipt.identity),
              receipt.status == .accepted, let artifact = receipt.artifact, let acceptance = receipt.acceptance,
              let consumption = invitationConsumptionRecordsByInvitationID[artifact.invitationID],
              owner.referencesSameSigningIdentity(as: ChatInvitationProofUtility.identity(from: artifact.inviterIdentity)),
              subject.matches(ChatInvitationProofUtility.identity(from: artifact.invitedIdentity)) else { return false }
        if !established {
            guard let decision = liveInvitation(for: subject), decision.id == receipt.groupID,
                  !ChatInvitationProofUtility.isExpired(artifact.expiresAt) else { throw FlowError.denied }
        } else if receipt.groupID != nil && currentDecision(receipt) == nil {
            return false
        }
        try ChatInvitationProofUtility.verifyStoredAcceptance(acceptance, for: artifact, cellUUID: uuid)
        return consumption.matches(artifact: artifact, acceptance: acceptance,
                                   artifactHash: try ChatInvitationProofUtility.invitationHash(for: artifact))
    }

    private func provesOwner(_ requester: Identity) async -> Bool {
        guard owner.referencesSameSigningIdentity(as: requester),
              await verifyRequesterIdentityControl(requester) else { return false }
        return owner.referencesSameSigningIdentity(as: requester)
    }

    // Before a contract exists, the invitee can submit only a proof for
    // their own signed artifact. No general keypath access or relay authority.
    public override func set(keypath: String, value: ValueType, requester: Identity) async throws -> ValueType? {
        switch keypath {
        case "audience.generateInvitationAcceptance":
            guard await verifyRequesterIdentityControl(requester) else { throw FlowError.denied }
            return await generateInvitationAcceptance(payload: value, requester: requester)
        case "audience.acceptInvitationArtifact", "audience.inspectInvitationArtifact":
            try await ensureRuntimeReady()
            let accepting = keypath == "audience.acceptInvitationArtifact"
            let input = accepting ? (objectValue(value)?["artifact"] ?? value) : value
            if let artifact = invitationArtifactValue(from: input) {
                guard await registryAccess(artifact, requester: requester) != nil else { throw FlowError.denied }
                if accepting { return await acceptInvitationArtifact(payload: value, requester: requester) }
                return await inspectInvitationArtifact(payload: value, requester: requester)
            }
        default: break
        }
        return try await super.set(keypath: keypath, value: value, requester: requester)
    }

    private func acceptInvitationArtifact(payload: ValueType, requester: Identity) async -> ValueType? {
        let object = objectValue(payload) ?? [:]
        guard let artifact = invitationArtifactValue(from: object["artifact"] ?? payload),
              let acceptance = invitationAcceptanceValue(from: object["acceptance"]) else {
            return .string("error: invalid invitation artifact acceptance payload")
        }

        guard let access = await registryAccess(artifact, requester: requester) else { return .string("denied") }
        let outcome = await recordAcceptance(artifact, acceptance)
        switch outcome {
        case let .failure(message):
            return .string(message)
        case let .accepted(record, idempotent):
            var receipt: Object = [
                "status": .string("accepted"),
                "idempotent": .bool(idempotent),
                "invitationID": .string(artifact.invitationID),
                "acceptanceID": .string(acceptance.acceptanceID),
                "invitation": .object(record.objectValue())
            ]
            if access == .owner {
                receipt["audience"] = .object(await audiencePayload(for: requester))
            }
            return .object(receipt)
        }
    }

    private enum AcceptanceOutcome {
        case failure(String)
        case accepted(ChatInvitationRecord, idempotent: Bool)
    }

    private func recordAcceptance(_ artifact: ChatInvitationArtifact,
                                  _ acceptance: ChatInvitationAcceptance) async -> AcceptanceOutcome {
        do {
            guard owner.referencesSameSigningIdentity(as: ChatInvitationProofUtility.identity(from: artifact.inviterIdentity)) else {
                return .failure("error: invitation signer mismatch")
            }
            _ = try await ChatInvitationProofUtility.verifyInvitationArtifact(
                artifact,
                expectedChatCellUUID: uuid,
                expectedInviterUUID: owner.uuid
            )
            _ = try await ChatInvitationProofUtility.verifyAcceptance(
                acceptance,
                for: artifact,
                expectedChatCellUUID: uuid
            )

            return await withAdmissionFactChanges { _ in
                consumeVerifiedAcceptance(artifact, acceptance)
            }
        } catch {
            return .failure("error: \(error)")
        }
    }

    private func consumeVerifiedAcceptance(_ artifact: ChatInvitationArtifact,
                                           _ acceptance: ChatInvitationAcceptance) -> AcceptanceOutcome {
        do {
            let inviteeIdentity = ChatInvitationProofUtility.identity(from: artifact.invitedIdentity)
            guard var record = deliveryReceipts[inviteeIdentity.uuid] else {
                return .failure("error: invitation record not found for artifact")
            }

            guard record.identity.referencesSameSigningIdentity(as: inviteeIdentity),
                  let currentArtifact = record.artifact else {
                return .failure("error: invitation artifact is no longer active")
            }

            let artifactHash = try ChatInvitationProofUtility.invitationHash(for: artifact)
            let currentArtifactHash = try ChatInvitationProofUtility.invitationHash(for: currentArtifact)

            guard currentArtifact.invitationID == artifact.invitationID,
                  currentArtifactHash == artifactHash else {
                return .failure("error: invitation artifact has been superseded")
            }

            if record.status == .revoked {
                return .failure("error: invitation artifact has been revoked")
            }

            if record.status == .declined {
                return .failure("error: invitation artifact has been declined")
            }

            guard let decision = currentDecision(record), decision.permitsAdmission(at: authorizationClock()) else {
                return .failure("error: invitation no longer active")
            }
            if invitationArtifactInspectionState(for: artifact, currentRecord: record) == .expired {
                return .failure("error: invitation artifact has expired")
            }

            if let existing = invitationConsumptionRecordsByInvitationID[artifact.invitationID] {
                guard record.status == .accepted, record.acceptance?.acceptanceID == acceptance.acceptanceID,
                      existing.matches(artifact: artifact, acceptance: acceptance, artifactHash: artifactHash) else {
                    return .failure("error: invitation artifact already consumed")
                }
                return .accepted(record, idempotent: true)
            }
            if invitationConsumptionRecordsByInvitationID.values.contains(where: { $0.acceptanceID == acceptance.acceptanceID }) {
                return .failure("error: acceptance proof already consumed")
            }

            let now = Self.timestampString()
            // Enrich only this verified record, never a UUID-matching participant
            // or a revoked or superseded invitation.
            if record.identity.publicKeyAgreementSecureKey == nil,
               let key = acceptance.inviteeKeyAgreementKey, !key.isEmpty {
                record.identity.publicKeyAgreementSecureKey = ChatInvitationProofUtility.keyAgreementSecureKey(key)
            }
            record.status = .accepted
            record.source = "artifactAccepted"
            record.updatedAt = now
            record.artifact = artifact
            record.acceptance = acceptance
            deliveryReceipts[inviteeIdentity.uuid] = record
            invitationConsumptionRecordsByInvitationID[artifact.invitationID] = ChatInvitationConsumptionRecord(
                invitationID: artifact.invitationID,
                acceptanceID: acceptance.acceptanceID,
                inviteeIdentityUUID: inviteeIdentity.uuid,
                artifactHash: artifactHash,
                consumedAt: now
            )
            syncInvitationArtifactLedger(for: artifact, record: record, stateOverride: .consumed, at: now)

            noteAudienceMembershipMutation(reason: "artifactAccepted")
            invalidateAllPreparedEnvelopeDrafts()

            return .accepted(record, idempotent: false)
        } catch {
            return .failure("error: \(error)")
        }
    }

    private func inviteIdentities(from payload: ValueType, source: String, requester: Identity) async throws -> Object {
        for identity in deduplicatedIdentities(from: identities(from: payload)) where identity.uuid != owner.uuid {
            let principal = identity.publicIdentitySnapshot()
            let decision = try await invite(principal, expiresAt: nil, requester: requester)
            await withAdmissionFactChanges { report in
                guard localGroupInvitations.contains(decision) else { return }
                if let previous = deliveryReceipts[principal.uuid], previous.acceptance != nil,
                   let artifact = previous.artifact {
                    if !previous.identity.referencesSameSigningIdentity(as: principal) {
                        // Keep the signed proof needed by the first key's strict
                        // agreement when reusing the UUID's chat-v1 delivery slot.
                        if hasStoredAgreement(for: previous.identity) {
                            invitationConsumptionRecordsByInvitationID[artifact.invitationID]?.priorDelivery = previous
                        }
                    } else if let handle = acceptanceHandle {
                        report(ChatAdmissionCondition.invitationAccepted.rawValue, previous.identity, handle)
                    }
                }
                let timestamp = Self.timestampString()
                deliveryReceipts[principal.uuid] = ChatInvitationRecord(identity: principal, status: .pending,
                    source: source, createdAt: timestamp, updatedAt: timestamp, artifact: nil, acceptance: nil,
                    groupID: decision.id)
                noteAudienceMembershipMutation(reason: "inviteesUpdated")
                invalidateAllPreparedEnvelopeDrafts()
            }
        }
        return await audiencePayload(for: requester)
    }

    private func withdrawLegacyDeliveries(requester: Identity) async throws {
        let legacy = readAdmissionFactState { deliveryReceipts.values.filter { $0.groupID == nil } }
        for receipt in legacy {
            try await removeMember(uuid: receipt.identity.uuid, signingKeyFingerprint: nil, requester: requester)
        }
    }

    private func updateInvitationStatuses(
        from payload: ValueType, to status: ChatInvitationStatus, requester: Identity
    ) async throws -> ValueType {
        let receipts = readAdmissionFactState { deliveryReceipts }
        let decisions = localGroupInvitations
        let known = Set(receipts.keys).union(decisions.map(\.subjectUUID))
        let targets: Set<String>
        switch invitationTargetSelection(from: payload) {
        case .all: targets = known
        case .selected(let ids):
            guard ids.isSubset(of: known) else {
                return .string("error: invitation targets must all reference known invitation records")
            }
            targets = ids
        case .invalid: return .string("error: invalid invitation target payload")
        }
        for id in targets {
            var receipt = receipts[id]
            if status == .accepted {
                if var renewed = receipt, currentDecision(renewed) == nil {
                    let decision = try await invite(renewed.identity, expiresAt: nil, requester: requester)
                    renewed.groupID = decision.id
                    renewed.acceptance = nil
                    renewed.artifact = nil
                    receipt = renewed
                }
            } else {
                for decision in decisions where decision.subjectUUID == id {
                    try await revokeInvitation(id: decision.id, requester: requester)
                }
                if receipt?.groupID == nil && receipt != nil {
                    try await removeMember(uuid: id, signingKeyFingerprint: nil, requester: requester)
                }
            }
            guard var updated = receipt else { continue }
            await withAdmissionFactChanges { _ in
                guard deliveryReceipts[id]?.groupID == receipts[id]?.groupID else { return }
                updated.status = status
                updated.updatedAt = Self.timestampString()
                deliveryReceipts[id] = updated
                if let artifact = updated.artifact {
                    syncInvitationArtifactLedger(for: artifact, record: updated, at: updated.updatedAt)
                }
                noteAudienceMembershipMutation(reason: "invitationStatusChanged:\(status.rawValue)")
                invalidateAllPreparedEnvelopeDrafts()
            }
        }
        return .object(await audiencePayload(for: requester))
    }

    private func removeContextMembers(from payload: ValueType, requester: Identity) async throws -> ValueType {
        let removableContextMemberIDs = Set(participantRecords.keys.filter { $0 != owner.uuid })
            .union(localGroupInvitations.map(\.subjectUUID))
        let idsToRemove: Set<String>
        switch invitationTargetSelection(from: payload) {
        case .all:
            idsToRemove = removableContextMemberIDs
        case .selected(let targetUUIDs):
            guard targetUUIDs.isSubset(of: removableContextMemberIDs) else {
                return .string("error: context-member targets must all reference removable non-owner members")
            }
            idsToRemove = targetUUIDs
        case .invalid:
            return .string("error: invalid context-member target payload")
        }

        for id in idsToRemove {
            try await removeMember(uuid: id, signingKeyFingerprint: nil, requester: requester)
        }
        return .object(await audiencePayload(for: requester))
    }

    private enum InvitationTargetSelection {
        case all
        case selected(Set<String>)
        case invalid
    }

    private func invitationTargetSelection(
        from payload: ValueType,
        allowBooleanTrigger: Bool = false
    ) -> InvitationTargetSelection {
        if case .null = payload {
            return .all
        }
        if allowBooleanTrigger, payload == .bool(true) {
            return .all
        }
        guard case let .list(values) = payload else {
            return .invalid
        }
        if values.isEmpty {
            return .all
        }

        var targetUUIDs = Set<String>()
        for value in values {
            if let identity = identityValue(value) {
                targetUUIDs.insert(identity.uuid)
            } else if let uuid = stringValue(value), uuid.isEmpty == false {
                targetUUIDs.insert(resolveIdentity(explicitUUID: uuid)?.uuid ?? uuid)
            } else {
                return .invalid
            }
        }
        return targetUUIDs.isEmpty ? .invalid : .selected(targetUUIDs)
    }

    private func normalizeInvitationArtifactLedger() {
        for record in deliveryReceipts.values {
            guard let artifact = record.artifact else { continue }
            syncInvitationArtifactLedger(for: artifact, record: record, at: record.updatedAt)
        }
    }

    private func syncInvitationArtifactLedger(
        for artifact: ChatInvitationArtifact,
        record: ChatInvitationRecord,
        stateOverride: ChatInvitationArtifactInspectionState? = nil,
        at timestamp: String,
        supersededByInvitationID: String? = nil
    ) {
        guard let artifactHash = try? ChatInvitationProofUtility.invitationHash(for: artifact) else { return }
        var ledgerRecord = invitationArtifactLedgerByInvitationID[artifact.invitationID] ?? ChatInvitationArtifactLedgerRecord(
            invitationID: artifact.invitationID,
            invitedIdentityUUID: record.identity.uuid,
            artifactHash: artifactHash,
            createdAt: artifact.createdAt,
            expiresAt: artifact.expiresAt,
            state: .issued,
            recordStatus: record.status,
            acceptanceID: nil,
            consumedAt: nil,
            supersededByInvitationID: nil,
            supersededAt: nil,
            lastUpdatedAt: timestamp
        )

        ledgerRecord.invitedIdentityUUID = record.identity.uuid
        ledgerRecord.artifactHash = artifactHash
        ledgerRecord.createdAt = artifact.createdAt
        ledgerRecord.expiresAt = artifact.expiresAt
        ledgerRecord.state = stateOverride ?? invitationArtifactInspectionStateFromCurrentRecord(for: artifact, currentRecord: record)
        ledgerRecord.recordStatus = record.status
        ledgerRecord.acceptanceID = record.acceptance?.acceptanceID
        ledgerRecord.consumedAt = record.acceptance?.createdAt
        ledgerRecord.lastUpdatedAt = timestamp

        if let supersededByInvitationID {
            ledgerRecord.supersededByInvitationID = supersededByInvitationID
            ledgerRecord.supersededAt = timestamp
        } else if ledgerRecord.state != .superseded {
            ledgerRecord.supersededByInvitationID = nil
            ledgerRecord.supersededAt = nil
        }

        invitationArtifactLedgerByInvitationID[artifact.invitationID] = ledgerRecord
    }

    private func markInvitationArtifactLedgerState(
        invitationID: String,
        state: ChatInvitationArtifactInspectionState,
        recordStatus: ChatInvitationStatus?,
        at timestamp: String,
        supersededByInvitationID: String? = nil
    ) {
        guard var ledgerRecord = invitationArtifactLedgerByInvitationID[invitationID] else { return }
        ledgerRecord.state = state
        ledgerRecord.recordStatus = recordStatus
        ledgerRecord.lastUpdatedAt = timestamp
        if let supersededByInvitationID {
            ledgerRecord.supersededByInvitationID = supersededByInvitationID
            ledgerRecord.supersededAt = timestamp
        }
        invitationArtifactLedgerByInvitationID[invitationID] = ledgerRecord
    }

    private func persistInvitationArtifactLedgerBeforeClearingInvites() {
        let timestamp = Self.timestampString()
        for record in deliveryReceipts.values {
            guard let artifact = record.artifact else { continue }
            let currentState = invitationArtifactInspectionStateFromCurrentRecord(for: artifact, currentRecord: record)
            let stateToPersist: ChatInvitationArtifactInspectionState
            switch currentState {
            case .issued, .notIssued:
                stateToPersist = .revoked
            default:
                stateToPersist = currentState
            }
            syncInvitationArtifactLedger(for: artifact, record: record, stateOverride: stateToPersist, at: timestamp)
        }
    }

    private func sortedParticipants() -> [ChatParticipantRecord] {
        participantRecords.values.sorted { lhs, rhs in
            if lhs.messageCount != rhs.messageCount {
                return lhs.messageCount > rhs.messageCount
            }
            if lhs.lastSeenAt != rhs.lastSeenAt {
                return lhs.lastSeenAt > rhs.lastSeenAt
            }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }
    }

    private func sendMessage(payload: ValueType, requester: Identity) async -> ValueType? {
        guard let message = content.message(from: payload, requester: requester, defaultFormat: draft(for: requester).contentType) else {
            return .string("error: invalid chat payload")
        }
        return storeMessage(message, requester: requester)
    }

    private func sendComposedMessage(requester: Identity) async -> ValueType? {
        let currentDraft = draft(for: requester)
        let trimmed = currentDraft.body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else {
            return .string("error: empty composer body")
        }

        let message = ChatMessage(
            owner: requester.publicIdentitySnapshot(),
            content: trimmed,
            contentType: ChatContent.normalizedContentType(from: currentDraft.contentType),
            topic: topic
        )
        let preparedEnvelopeRecord = await usableDraft(for: requester)
        clearDraft(for: requester, keepContentType: true)
        return storeMessage(message, requester: requester, encryptedDraftRecord: preparedEnvelopeRecord)
    }

    private func storeMessage(
        _ message: ChatMessage,
        requester: Identity,
        encryptedDraftRecord: PreparedEnvelopeDraftRecord? = nil
    ) -> ValueType {
        let count = content.append(message)
        archiveEncryptedCompanionIfNeeded(for: message, draftRecord: encryptedDraftRecord)

        let participantUpdate = observeParticipant(requester: requester, action: "sentMessage", incrementMessageCount: true)
        let fields = messageObject(for: message)
        content.publish(message, fields: fields, origin: uuid) { cellOwnedFlowEmitter?($0) }
        publishParticipantEvent(participantUpdate.record, requester: requester)
        publishStatusEvent(requester: requester)

        return .object([
            "status": .string("sent"),
            "message": .object(messageObject(for: message, requester: requester)),
            "messageCount": .integer(count),
            "participantCount": .integer(participantRecords.count)
        ])
    }

    private func archiveEncryptedCompanionIfNeeded(for message: ChatMessage, draftRecord: PreparedEnvelopeDraftRecord?) {
        guard encryptedPersistenceMode.archivesSentEncryptedCompanions,
              let draftRecord else {
            return
        }

        encryptedMessageRecordsByMessageID[message.id] = PersistedEncryptedMessageRecord(
            messageID: message.id,
            senderIdentityUUID: draftRecord.senderIdentityUUID,
            senderDisplayName: draftRecord.senderDisplayName,
            contentType: draftRecord.contentType,
            topic: message.topic,
            recipients: draftRecord.recipients,
            recipientSigningFingerprints: draftRecord.recipientSigningFingerprints,
            envelope: draftRecord.envelope,
            source: "sendComposedMessage",
            persistedAt: Self.timestampString(),
            openStatus: "notOpened",
            lastOpenedAt: nil,
            lastOpenRecipientUUID: nil,
            lastSenderVerified: nil,
            lastOpenError: nil
        )
    }

    private func markEncryptedMessageOpenSuccess(messageID: String, recipientUUID: String, senderVerified: Bool) {
        guard var existing = encryptedMessageRecordsByMessageID[messageID] else { return }
        existing.openStatus = "opened"
        existing.lastOpenedAt = Self.timestampString()
        existing.lastOpenRecipientUUID = recipientUUID
        existing.lastSenderVerified = senderVerified
        existing.lastOpenError = nil
        encryptedMessageRecordsByMessageID[messageID] = existing
    }

    private func markEncryptedMessageOpenFailure(messageID: String, recipientUUID: String, error: Error) {
        guard var existing = encryptedMessageRecordsByMessageID[messageID] else { return }
        existing.openStatus = "failed"
        existing.lastOpenedAt = Self.timestampString()
        existing.lastOpenRecipientUUID = recipientUUID
        existing.lastSenderVerified = nil
        existing.lastOpenError = String(describing: error)
        encryptedMessageRecordsByMessageID[messageID] = existing
    }

    private func stringValue(_ value: ValueType?) -> String? {
        switch value {
        case .string(let string):
            return string
        case .integer(let integer):
            return String(integer)
        case .number(let number):
            return String(number)
        case .float(let float):
            return String(float)
        case .bool(let bool):
            return bool ? "true" : "false"
        default:
            return nil
        }
    }

    private func objectValue(_ value: ValueType?) -> Object? {
        if case let .object(object) = value {
            return object
        }
        return nil
    }

    private func identityValue(_ value: ValueType?) -> Identity? {
        switch value {
        case .identity(let identity):
            return identity
        case .object(let object):
            guard let data = try? JSONEncoder().encode(object),
                  let identity = try? JSONDecoder().decode(Identity.self, from: data) else {
                return nil
            }
            return identity
        default:
            return nil
        }
    }

    private func invitationArtifactValue(from value: ValueType?) -> ChatInvitationArtifact? {
        guard case let .object(object) = value,
              let data = try? JSONEncoder().encode(object) else {
            return nil
        }
        return try? JSONDecoder().decode(ChatInvitationArtifact.self, from: data)
    }

    private func invitationAcceptanceValue(from value: ValueType?) -> ChatInvitationAcceptance? {
        guard case let .object(object) = value,
              let data = try? JSONEncoder().encode(object) else {
            return nil
        }
        return try? JSONDecoder().decode(ChatInvitationAcceptance.self, from: data)
    }

    private func invitationArtifactInspectionState(
        for artifact: ChatInvitationArtifact,
        currentRecord: ChatInvitationRecord? = nil
    ) -> ChatInvitationArtifactInspectionState {
        if let ledgerRecord = invitationArtifactLedgerRecord(for: artifact) {
            return effectiveInvitationArtifactInspectionState(for: ledgerRecord)
        }
        return invitationArtifactInspectionStateFromCurrentRecord(for: artifact, currentRecord: currentRecord)
    }

    private func invitationArtifactInspectionStateFromCurrentRecord(
        for artifact: ChatInvitationArtifact,
        currentRecord: ChatInvitationRecord? = nil
    ) -> ChatInvitationArtifactInspectionState {
        guard let record = currentRecord ?? deliveryReceipts[artifact.invitedIdentity.uuid] else {
            return .notFound
        }
        guard let currentArtifact = record.artifact else {
            return .notIssued
        }
        guard let currentArtifactHash = try? ChatInvitationProofUtility.invitationHash(for: currentArtifact),
              let artifactHash = try? ChatInvitationProofUtility.invitationHash(for: artifact) else {
            return .notFound
        }

        guard currentArtifact.invitationID == artifact.invitationID,
              currentArtifactHash == artifactHash else {
            return .superseded
        }

        if record.status == .revoked {
            return .revoked
        }
        if record.status == .declined {
            return .declined
        }
        if record.acceptance != nil {
            return .consumed
        }
        if ChatInvitationProofUtility.isExpired(artifact.expiresAt) {
            return .expired
        }
        return .issued
    }

    private func invitationArtifactLedgerRecord(for artifact: ChatInvitationArtifact) -> ChatInvitationArtifactLedgerRecord? {
        guard let artifactHash = try? ChatInvitationProofUtility.invitationHash(for: artifact),
              let ledgerRecord = readAdmissionFactState({ invitationArtifactLedgerByInvitationID[artifact.invitationID] }),
              ledgerRecord.artifactHash == artifactHash else {
            return nil
        }
        return ledgerRecord
    }

    private func effectiveInvitationArtifactInspectionState(for ledgerRecord: ChatInvitationArtifactLedgerRecord) -> ChatInvitationArtifactInspectionState {
        if ledgerRecord.state == .issued {
            guard let record = deliveryReceipts[ledgerRecord.invitedIdentityUUID],
                  record.artifact?.invitationID == ledgerRecord.invitationID,
                  currentDecision(record) != nil else { return .revoked }
            if ChatInvitationProofUtility.isExpired(ledgerRecord.expiresAt) { return .expired }
        }
        return ledgerRecord.state
    }

    private func invitationArtifactInspectionObject(for artifact: ChatInvitationArtifact) -> Object {
        let record = deliveryReceipts[artifact.invitedIdentity.uuid]
        let ledgerRecord = invitationArtifactLedgerRecord(for: artifact)
        let state = ledgerRecord.map(effectiveInvitationArtifactInspectionState(for:)) ?? invitationArtifactInspectionStateFromCurrentRecord(for: artifact, currentRecord: record)
        let currentArtifact = record?.artifact

        return [
            "state": .string(state.rawValue),
            "acceptanceAllowed": .bool(state.acceptanceAllowed),
            "invitationID": .string(artifact.invitationID),
            "chatCellUUID": .string(artifact.chatCellUUID),
            "invitedIdentityUUID": .string(artifact.invitedIdentity.uuid),
            "recordFound": .bool(record != nil),
            "recordStatus": record.map { .string($0.status.rawValue) } ?? ledgerRecord?.recordStatus.map { .string($0.rawValue) } ?? .null,
            "currentInvitationID": currentArtifact.map { .string($0.invitationID) } ?? .null,
            "currentArtifactIssuedAt": currentArtifact.map { .string($0.createdAt) } ?? .null,
            "currentArtifactExpiresAt": currentArtifact.map { .string($0.expiresAt) } ?? .null,
            "consumedAt": record?.acceptance.map { .string($0.createdAt) } ?? ledgerRecord?.consumedAt.map { .string($0) } ?? .null,
            "acceptanceID": record?.acceptance.map { .string($0.acceptanceID) } ?? ledgerRecord?.acceptanceID.map { .string($0) } ?? .null,
            "reason": .string(invitationArtifactInspectionReason(for: state))
        ]
    }

    private func invitationArtifactLedgerObject(_ record: ChatInvitationArtifactLedgerRecord) -> Object {
        let effectiveState = effectiveInvitationArtifactInspectionState(for: record)
        return [
            "invitationID": .string(record.invitationID),
            "invitedIdentityUUID": .string(record.invitedIdentityUUID),
            "artifactHash": .data(record.artifactHash),
            "createdAt": .string(record.createdAt),
            "expiresAt": .string(record.expiresAt),
            "state": .string(effectiveState.rawValue),
            "acceptanceAllowed": .bool(effectiveState.acceptanceAllowed),
            "recordStatus": record.recordStatus.map { .string($0.rawValue) } ?? .null,
            "acceptanceID": record.acceptanceID.map { .string($0) } ?? .null,
            "consumedAt": record.consumedAt.map { .string($0) } ?? .null,
            "supersededByInvitationID": record.supersededByInvitationID.map { .string($0) } ?? .null,
            "supersededAt": record.supersededAt.map { .string($0) } ?? .null,
            "lastUpdatedAt": .string(record.lastUpdatedAt),
            "reason": .string(invitationArtifactInspectionReason(for: effectiveState))
        ]
    }

    private func invitationArtifactInspectionReason(for state: ChatInvitationArtifactInspectionState) -> String {
        switch state {
        case .notFound:
            return "Ingen invitasjonsrecord finnes for artifactets invited identity."
        case .notIssued:
            return "Invitasjonsrecord finnes, men har ikke et aktivt artifact akkurat nå."
        case .issued:
            return "Artifactet er gjeldende og kan aksepteres."
        case .expired:
            return "Artifactet er gjeldende for recorden, men er utløpt."
        case .consumed:
            return "Artifactet er allerede konsumert av en tidligere aksept."
        case .revoked:
            return "Artifactet tilhører en invitasjon som er tilbakekalt."
        case .declined:
            return "Artifactet tilhører en invitasjon som er avslått og må re-utstedes før ny aksept."
        case .superseded:
            return "Artifactet matcher ikke lenger gjeldende utstedte artifact for denne invitasjonsrecorden."
        }
    }

    private func stringListValue(_ value: ValueType?) -> [String]? {
        guard case let .list(values) = value else { return nil }
        let strings = values.compactMap { stringValue($0) }
        return strings.isEmpty ? nil : strings
    }

    private func identities(from payload: ValueType) -> [Identity] {
        guard case let .list(values) = payload else { return [] }
        return values.compactMap { item in
            if let identity = identityValue(item) {
                return identity
            }
            if let uuid = stringValue(item) {
                return resolveIdentity(explicitUUID: uuid)
            }
            return nil
        }
    }

    private func resolveIdentity(
        directValue: ValueType? = nil,
        explicitUUID: String? = nil,
        fallback: Identity? = nil
    ) -> Identity {
        if let identity = identityValue(directValue) {
            return identity
        }
        if let explicitUUID, let resolved = resolveIdentity(explicitUUID: explicitUUID) {
            return resolved
        }
        return fallback ?? owner
    }

    private func resolveIdentity(explicitUUID: String) -> Identity? {
        if explicitUUID == owner.uuid {
            return owner
        }
        if let participant = participantIdentitiesByUUID[explicitUUID] {
            return participant
        }
        return readAdmissionFactState {
            deliveryReceipts[explicitUUID]?.identity
        }
    }

    private func envelopeValue(from payload: ValueType) -> EncryptedContentEnvelope? {
        let object = objectValue(payload) ?? [:]
        let envelopeObject = objectValue(object["envelope"]) ?? object

        guard let headerObject = objectValue(envelopeObject["header"]),
              let header = encryptedEnvelopeHeader(from: headerObject),
              let combinedCiphertextBase64 = stringValue(envelopeObject["combinedCiphertextBase64"]),
              let combinedCiphertext = Data(base64Encoded: combinedCiphertextBase64) else {
            return nil
        }

        let senderSignature: Data?
        if let senderSignatureBase64 = stringValue(envelopeObject["senderSignatureBase64"]) {
            senderSignature = Data(base64Encoded: senderSignatureBase64)
        } else {
            senderSignature = nil
        }

        return EncryptedContentEnvelope(
            header: header,
            combinedCiphertext: combinedCiphertext,
            senderSignature: senderSignature
        )
    }

    private func encryptedEnvelopeHeader(from object: Object) -> EncryptedContentEnvelopeHeader? {
        guard let suiteID = stringValue(object["suiteID"]),
              let contentAlgorithmRaw = stringValue(object["contentAlgorithm"]),
              let contentAlgorithm = ContentEncryptionAlgorithm(rawValue: contentAlgorithmRaw),
              let keyWrappingRaw = stringValue(object["keyWrappingAlgorithm"]),
              let keyWrappingAlgorithm = ContentKeyWrappingAlgorithm(rawValue: keyWrappingRaw),
              let createdAt = stringValue(object["createdAt"]),
              case let .list(recipientValues)? = object["recipientKeys"] else {
            return nil
        }

        let recipientKeys = recipientValues.compactMap { item -> WrappedContentKeyDescriptor? in
            guard let descriptorObject = objectValue(item),
                  let recipientKeyID = stringValue(descriptorObject["recipientKeyID"]),
                  let algorithmRaw = stringValue(descriptorObject["algorithm"]),
                  let algorithm = ContentKeyWrappingAlgorithm(rawValue: algorithmRaw),
                  let wrappedKeyMaterialBase64 = stringValue(descriptorObject["wrappedKeyMaterialBase64"]),
                  let wrappedKeyMaterial = Data(base64Encoded: wrappedKeyMaterialBase64) else {
                return nil
            }

            let recipientCurveType = stringValue(descriptorObject["recipientCurveType"]).flatMap(CurveType.init(rawValue:))
            let recipientAlgorithm = stringValue(descriptorObject["recipientAlgorithm"]).flatMap(CurveAlgorithm.init(rawValue:))
            let ephemeralPublicKey = stringValue(descriptorObject["ephemeralPublicKeyBase64"]).flatMap { Data(base64Encoded: $0) }

            return WrappedContentKeyDescriptor(
                recipientIdentityUUID: stringValue(descriptorObject["recipientIdentityUUID"]),
                recipientKeyID: recipientKeyID,
                algorithm: algorithm,
                wrappedKeyMaterial: wrappedKeyMaterial,
                recipientCurveType: recipientCurveType,
                recipientAlgorithm: recipientAlgorithm,
                ephemeralPublicKey: ephemeralPublicKey
            )
        }

        guard recipientKeys.count == recipientValues.count else {
            return nil
        }

        return EncryptedContentEnvelopeHeader(
            version: integerValue(object["version"]) ?? 1,
            suiteID: suiteID,
            contentAlgorithm: contentAlgorithm,
            keyWrappingAlgorithm: keyWrappingAlgorithm,
            senderKeyID: stringValue(object["senderKeyID"]),
            recipientKeys: recipientKeys,
            createdAt: createdAt,
            keyID: stringValue(object["keyID"]),
            envelopeGeneration: integerValue(object["envelopeGeneration"]),
            associatedDataContext: stringValue(object["associatedDataContext"])
        )
    }

    private func integerValue(_ value: ValueType?) -> Int? {
        switch value {
        case .integer(let integer):
            return integer
        case .number(let number):
            return number
        case .float(let float):
            return Int(float)
        case .string(let string):
            return Int(string)
        default:
            return nil
        }
    }

    private func parsedAssociatedDataContext(_ value: String?) -> (topic: String?, contentType: String?) {
        guard let value, value.hasPrefix("chat:") else {
            return (nil, nil)
        }
        let components = value.split(separator: ":", omittingEmptySubsequences: false)
        guard components.count >= 3 else {
            return (nil, nil)
        }
        let topic = String(components[1])
        let contentType = components.dropFirst(2).joined(separator: ":")
        return (topic.isEmpty ? nil : topic, contentType.isEmpty ? nil : contentType)
    }

    private func publishParticipantEvent(_ participant: ChatParticipantRecord, requester: Identity) {
        var flowElement = FlowElement(
            id: participant.id,
            title: "Chat participant",
            content: .object(participant.objectValue(presentationScopeID: uuid)),
            properties: FlowElement.Properties(type: .event, contentType: .object)
        )
        flowElement.topic = "chat.participant"
        flowElement.origin = uuid
        cellOwnedFlowEmitter?(flowElement)
    }

    private func publishStatusEvent(requester: Identity) {
        var flowElement = FlowElement(
            id: UUID().uuidString,
            title: "Chat status",
            content: .object(statusPayloadObject()),
            properties: FlowElement.Properties(type: .event, contentType: .object)
        )
        flowElement.topic = "chat.status"
        flowElement.origin = uuid
        cellOwnedFlowEmitter?(flowElement)
    }

    private func startEmitter(requester: Identity) async -> ValueType {
        if running {
            if emitterTask == nil {
                await resumeEmitterIfNeeded()
                publishStatusEvent(requester: requester)
                return .string("resumed")
            }
            publishStatusEvent(requester: requester)
            return .string("already running")
        }
        running = true
        await resumeEmitterIfNeeded()
        publishStatusEvent(requester: requester)
        return .string("ok")
    }

    private func stopEmitter(requester: Identity) async -> ValueType {
        running = false
        emitterTask?.cancel()
        emitterTask = nil
        publishStatusEvent(requester: requester)
        return .string("ok")
    }

    private func resumeEmitterIfNeeded() async {
        emitterTask?.cancel()
        emitterTask = Task { [weak self] in
            guard let self else { return }
            while self.running, Task.isCancelled == false {
                let seconds = Double.random(in: 2.0 ... 4.0)
                let nanoseconds = UInt64(seconds * 1_000_000_000)
                try? await Task.sleep(nanoseconds: nanoseconds)
                if Task.isCancelled || self.running == false {
                    break
                }
                let generated = ChatMessage.generate(owner: self.owner)
                _ = self.storeMessage(generated, requester: self.owner)
            }
        }
    }

    var runtimeEmitterIsActive: Bool {
        emitterTask != nil
    }

    private static func timestampString(_ date: Date = Date()) -> String {
        timestampFormatter.string(from: date)
    }

    private func registerContracts(requester: Identity) async {
        await registerExploreContract(
            requester: requester,
            key: "status",
            method: .get,
            input: .null,
            returns: ExploreContract.schema(type: "string", description: "Chat status summary, denial, or failure."),
            permissions: ["r---"],
            required: false,
            description: .string("Returns the current chat summary including message and participant counts.")
        )

        await registerExploreContract(
            requester: requester,
            key: "state",
            method: .get,
            input: .null,
            returns: ExploreContract.oneOfSchema(
                options: [Self.chatStateSchema(), ExploreContract.schema(type: "string")],
                description: "Returns the current chat state or a denial/failure string."
            ),
            permissions: ["r---"],
            required: false,
            description: .string("Returns the full chat state including participants, messages, composer state, and format metadata.")
        )

        for key in ["crypto", "crypto.state"] {
            await registerExploreContract(
                requester: requester,
                key: key,
                method: .get,
                input: .null,
                returns: ExploreContract.oneOfSchema(
                    options: [Self.cryptoStateSchema(), ExploreContract.schema(type: "string")],
                    description: "Returns the declared chat crypto bootstrap state or a denial/failure string."
                ),
                permissions: ["r---"],
                required: false,
                description: .string("Returns declared chat crypto policy and suite metadata. This is bootstrap state only; payload encryption is not active yet.")
            )
        }

        await registerExploreContract(
            requester: requester,
            key: "crypto.policy",
            method: .get,
            input: .null,
            returns: ExploreContract.oneOfSchema(
                options: [Self.cryptoPolicySchema(), ExploreContract.schema(type: "string")],
                description: "Returns the preferred and accepted chat crypto policy or a denial/failure string."
            ),
            permissions: ["r---"],
            required: false,
            description: .string("Returns the declared crypto policy that future encrypted chat envelopes should follow.")
        )

        await registerExploreContract(
            requester: requester,
            key: "crypto.supportedSuites",
            method: .get,
            input: .null,
            returns: ExploreContract.oneOfSchema(
                options: [ExploreContract.listSchema(item: Self.cryptoSuiteSchema()), ExploreContract.schema(type: "string")],
                description: "Returns the list of supported chat crypto suites or a denial/failure string."
            ),
            permissions: ["r---"],
            required: false,
            description: .string("Lists the content-crypto suites that this chat cell knows how to negotiate.")
        )

        await registerExploreContract(
            requester: requester,
            key: "crypto.recipients",
            method: .get,
            input: .null,
            returns: ExploreContract.oneOfSchema(
                options: [ExploreContract.listSchema(item: Self.recipientDescriptorSchema()), ExploreContract.schema(type: "string")],
                description: "Returns the currently known encryption recipients or a denial/failure string."
            ),
            permissions: ["r---"],
            required: false,
            description: .string("Lists the currently known recipient identities and their key-agreement public keys for envelope preparation.")
        )

        await registerExploreContract(
            requester: requester,
            key: "crypto.membership",
            method: .get,
            input: .null,
            returns: ExploreContract.oneOfSchema(
                options: [Self.cryptoMembershipSchema(), ExploreContract.schema(type: "string")],
                description: "Returns the current resolved membership fingerprint/version state or a denial/failure string."
            ),
            permissions: ["r---"],
            required: false,
            description: .string("Returns the current resolved chat membership snapshot that future encrypted envelopes should target.")
        )

        await registerExploreContract(
            requester: requester,
            key: "crypto.rekeyStatus",
            method: .get,
            input: .null,
            returns: ExploreContract.oneOfSchema(
                options: [Self.cryptoRekeyStatusSchema(), ExploreContract.schema(type: "string")],
                description: "Returns whether resolved membership has drifted from the latest acknowledged rekey checkpoint."
            ),
            permissions: ["r---"],
            required: false,
            description: .string("Returns the current rekey advisory state, including the latest acknowledged checkpoint and whether membership has changed since then.")
        )

        await registerExploreContract(
            requester: requester,
            key: "crypto.persistencePolicy",
            method: .get,
            input: .null,
            returns: ExploreContract.oneOfSchema(
                options: [Self.cryptoPersistencePolicySchema(), ExploreContract.schema(type: "string")],
                description: "Returns the encrypted draft/message persistence policy or a denial/failure string."
            ),
            permissions: ["r---"],
            required: false,
            description: .string("Describes whether encrypted envelopes are kept only as draft cache or also archived as encrypted companions for sent composed messages.")
        )

        await registerExploreContract(
            requester: requester,
            key: "crypto.persistenceMode",
            method: .get,
            input: .null,
            returns: ExploreContract.schema(type: "string", description: "Current encrypted persistence mode."),
            permissions: ["r---"],
            required: false,
            description: .string("Returns the current encrypted persistence mode.")
        )

        await registerExploreContract(
            requester: requester,
            key: "crypto.persistenceMode",
            method: .set,
            input: ExploreContract.schema(type: "string", description: "One of `draftCacheOnly` or `draftAndSentArchive`."),
            returns: ExploreContract.oneOfSchema(
                options: [Self.cryptoPersistencePolicySchema(), ExploreContract.schema(type: "string")],
                description: "Returns the updated encrypted persistence policy or a denial/failure string."
            ),
            permissions: ["-w--"],
            required: false,
            description: .string("Changes whether encrypted envelopes are kept only as requester draft cache or also archived for sent composed messages.")
        )

        await registerExploreContract(
            requester: requester,
            key: "crypto.encryptedMessages",
            method: .get,
            input: .null,
            returns: ExploreContract.oneOfSchema(
                options: [ExploreContract.listSchema(item: Self.persistedEncryptedMessageSchema()), ExploreContract.schema(type: "string")],
                description: "Returns locally persisted encrypted companion envelopes or a denial/failure string."
            ),
            permissions: ["r---"],
            required: false,
            description: .string("The owner sees the full archive. Members receive intact envelopes addressed to their own key.")
        )

        await registerExploreContract(
            requester: requester,
            key: "crypto.draftEnvelope",
            method: .get,
            input: .null,
            returns: ExploreContract.oneOfSchema(
                options: [Self.preparedEnvelopeSchema(), .null, ExploreContract.schema(type: "string")],
                description: "Returns the requester-scoped prepared envelope draft cache, null, or a denial/failure string."
            ),
            permissions: ["r---"],
            required: false,
            description: .string("Returns the last prepared encrypted draft envelope for the requester, if one has been cached.")
        )

        await registerExploreContract(
            requester: requester,
            key: "crypto.prepareDraftEnvelope",
            method: .set,
            input: ExploreContract.oneOfSchema(
                options: [
                    .null,
                    ExploreContract.schema(type: "bool", description: "Compatibility trigger that uses the current draft."),
                    ExploreContract.schema(type: "string", description: "Optional plaintext override."),
                    ExploreContract.objectSchema(
                        properties: [
                            "content": ExploreContract.schema(type: "string"),
                            "body": ExploreContract.schema(type: "string"),
                            "text": ExploreContract.schema(type: "string"),
                            "contentType": ExploreContract.schema(type: "string"),
                            "format": ExploreContract.schema(type: "string"),
                            "recipientIDs": ExploreContract.listSchema(item: ExploreContract.schema(type: "string"))
                        ],
                        description: "Optional envelope preparation overrides."
                    )
                ],
                description: "Uses the current composer draft by default and can optionally override body, content type, or recipient selection."
            ),
            returns: ExploreContract.oneOfSchema(
                options: [Self.preparedEnvelopeSchema(), ExploreContract.schema(type: "string")],
                description: "Returns a prepared encrypted content envelope preview or a denial/failure string."
            ),
            permissions: ["-w--"],
            required: false,
            description: .string("Prepares a signed preview. Member drafts target active contract holders and the owner. The owner retains the configured audience.")
        )

        await registerExploreContract(
            requester: requester,
            key: "crypto.requestRekey",
            method: .set,
            input: ExploreContract.oneOfSchema(
                options: [
                    .null,
                    ExploreContract.schema(type: "string", description: "Optional human-readable reason."),
                    ExploreContract.objectSchema(
                        properties: [
                            "reason": ExploreContract.schema(type: "string"),
                            "source": ExploreContract.schema(type: "string")
                        ],
                        description: "Optional reason/source metadata for acknowledging the current membership as the new rekey checkpoint."
                    )
                ],
                description: "Optional metadata describing why the current membership is being acknowledged as the next rekey checkpoint."
            ),
            returns: ExploreContract.oneOfSchema(
                options: [
                    ExploreContract.objectSchema(
                        properties: [
                            "status": ExploreContract.schema(type: "string"),
                            "membershipVersion": ExploreContract.schema(type: "integer"),
                            "envelopeGeneration": ExploreContract.schema(type: "integer"),
                            "rekeyStatus": Self.cryptoRekeyStatusSchema(),
                            "membership": Self.cryptoMembershipSchema()
                        ],
                        requiredKeys: ["status", "membershipVersion", "envelopeGeneration", "rekeyStatus", "membership"],
                        description: "Acknowledged rekey checkpoint response."
                    ),
                    ExploreContract.schema(type: "string")
                ],
                description: "Returns the updated rekey checkpoint state or a denial/failure string."
            ),
            permissions: ["-w--"],
            required: false,
            description: .string("Acknowledges the current resolved membership as the next crypto rekey checkpoint without changing the admission or signing model.")
        )

        await registerExploreContract(
            requester: requester,
            key: "crypto.openEnvelope",
            method: .set,
            input: Self.openEnvelopeInputSchema(),
            returns: ExploreContract.oneOfSchema(
                options: [Self.openedEnvelopeSchema(), ExploreContract.schema(type: "string")],
                description: "Returns opened plaintext metadata or a denial/failure string."
            ),
            permissions: ["-w--"],
            required: false,
            description: .string("Opens and verifies a prepared encrypted envelope only for the cryptographically proved requester identity.")
        )

        await registerExploreContract(
            requester: requester,
            key: "crypto.clearDraftEnvelope",
            method: .set,
            input: ExploreContract.oneOfSchema(
                options: [.null, ExploreContract.schema(type: "bool"), ExploreContract.schema(type: "object")],
                description: "Payload is ignored; any value clears the requester-scoped draft envelope cache."
            ),
            returns: ExploreContract.oneOfSchema(options: [.null, ExploreContract.schema(type: "string")]),
            permissions: ["-w--"],
            required: false,
            description: .string("Clears the requester-scoped encrypted draft-envelope cache.")
        )

        await registerExploreContract(
            requester: requester,
            key: "crypto.clearEncryptedMessages",
            method: .set,
            input: ExploreContract.oneOfSchema(
                options: [.null, ExploreContract.schema(type: "bool"), ExploreContract.schema(type: "object")],
                description: "Payload is ignored; any value clears the encrypted companion-message archive."
            ),
            returns: ExploreContract.oneOfSchema(options: [.null, ExploreContract.schema(type: "string")]),
            permissions: ["-w--"],
            required: false,
            description: .string("Clears the locally persisted encrypted companion-envelope archive.")
        )

        await registerExploreContract(
            requester: requester,
            key: "audience",
            method: .get,
            input: .null,
            returns: ExploreContract.oneOfSchema(
                options: [Self.audienceStateSchema(), ExploreContract.schema(type: "string")],
                description: "Returns the chat audience strategy or a denial/failure string."
            ),
            permissions: ["r---"],
            required: false,
            description: .string("Describes how the chat resolves recipients: from context, explicit invites, or both.")
        )

        await registerExploreContract(
            requester: requester,
            key: "audience.mode",
            method: .get,
            input: .null,
            returns: ExploreContract.schema(type: "string", description: "Current audience mode."),
            permissions: ["r---"],
            required: false,
            description: .string("Returns the current chat audience mode.")
        )

        await registerExploreContract(
            requester: requester,
            key: "audience.mode",
            method: .set,
            input: ExploreContract.schema(type: "string", description: "One of `contextMembers`, `invitedIdentities`, or `hybrid`."),
            returns: ExploreContract.oneOfSchema(
                options: [Self.audienceStateSchema(), ExploreContract.schema(type: "string")],
                description: "Returns the updated audience state or a denial/failure string."
            ),
            permissions: ["-w--"],
            required: false,
            description: .string("Changes whether the chat inherits recipients from context, explicit invites, or both.")
        )

        for key in ["audience.inheritedRecipients", "audience.invitedRecipients", "audience.resolvedRecipients"] {
            await registerExploreContract(
                requester: requester,
                key: key,
                method: .get,
                input: .null,
                returns: ExploreContract.oneOfSchema(
                    options: [ExploreContract.listSchema(item: Self.audienceRecipientSchema()), ExploreContract.schema(type: "string")],
                    description: "Returns the requested audience recipient list or a denial/failure string."
                ),
                permissions: ["r---"],
                required: false,
                description: .string("Returns display-ready audience recipients for the selected audience source.")
            )
        }

        await registerExploreContract(
            requester: requester,
            key: "audience.invitations",
            method: .get,
            input: .null,
            returns: ExploreContract.oneOfSchema(
                options: [ExploreContract.listSchema(item: Self.invitationSchema()), ExploreContract.schema(type: "string")],
                description: "Returns invitation lifecycle records or a denial/failure string."
            ),
            permissions: ["r---"],
            required: false,
            description: .string("Returns explicit invitation records with lifecycle status such as pending, accepted, declined, or revoked.")
        )

        await registerExploreContract(
            requester: requester,
            key: "audience.invitationLedger",
            method: .get,
            input: .null,
            returns: ExploreContract.oneOfSchema(
                options: [ExploreContract.listSchema(item: Self.invitationArtifactLedgerSchema()), ExploreContract.schema(type: "string")],
                description: "Returns the durable invitation artifact inspection ledger or a denial/failure string."
            ),
            permissions: ["r---"],
            required: false,
            description: .string("Returns persisted issue/consumption records for invitation artifacts so clients can inspect superseded, revoked, declined, expired, and consumed artifacts across restarts.")
        )

        await registerExploreContract(
            requester: requester,
            key: "audience.invitationArtifacts",
            method: .get,
            input: .null,
            returns: ExploreContract.oneOfSchema(
                options: [ExploreContract.listSchema(item: Self.invitationArtifactSchema()), ExploreContract.schema(type: "string")],
                description: "Returns signed invitation artifacts or a denial/failure string."
            ),
            permissions: ["r---"],
            required: false,
            description: .string("Returns signed chat invitation artifacts that can be transferred to invitees for proof-based acceptance.")
        )

        await registerExploreContract(
            requester: requester,
            key: "audience.inspectInvitationArtifact",
            method: .set,
            input: Self.invitationArtifactSchema(),
            returns: ExploreContract.oneOfSchema(
                options: [Self.invitationArtifactInspectionSchema(),
                          ExploreContract.objectSchema(properties: ["signatureValid": ExploreContract.schema(type: "bool"),
                                                                    "expired": ExploreContract.schema(type: "bool")],
                                                       requiredKeys: ["signatureValid", "expired"],
                                                       description: "Public artifact checks without registry information."),
                          ExploreContract.schema(type: "string")],
                description: "Only the proven owner or invitee receives registry state. Others receive artifact checks."
            ),
            permissions: ["-w--"],
            required: false,
            description: .string("Inspects whether a provided invitation artifact is still current, expired, consumed, revoked, declined, superseded, or unknown to this chat cell.")
        )

        await registerExploreContract(
            requester: requester,
            key: "audience.inviteIdentities",
            method: .set,
            input: ExploreContract.listSchema(
                item: ExploreContract.oneOfSchema(
                    options: [
                        ExploreContract.schema(type: "string", description: "Known identity UUID."),
                        ExploreContract.schema(type: "object", description: "Identity snapshot with public keys.")
                    ],
                    description: "Invitee reference."
                ),
                description: "List of identities or known UUIDs to invite."
            ),
            returns: ExploreContract.oneOfSchema(
                options: [Self.audienceStateSchema(), ExploreContract.schema(type: "string")],
                description: "Returns the updated audience state or a denial/failure string."
            ),
            permissions: ["-w--"],
            required: false,
            description: .string("Creates pending invitation records for explicit identities. Accepted invitations become resolved recipients when the audience mode allows it.")
        )

        await registerExploreContract(
            requester: requester,
            key: "audience.generateInvitationArtifacts",
            method: .set,
            input: ExploreContract.oneOfSchema(
                options: [
                    .null,
                    ExploreContract.schema(type: "bool", description: "True is a compatibility trigger for all eligible invitation records."),
                    ExploreContract.listSchema(item: ExploreContract.schema(type: "string")),
                    ExploreContract.listSchema(item: ExploreContract.schema(type: "object"))
                ],
                description: "Optional target list. Null, an empty list, or true generates artifacts for all eligible invitation records; unsupported shapes fail closed."
            ),
            returns: ExploreContract.oneOfSchema(
                options: [ExploreContract.listSchema(item: Self.invitationArtifactSchema()), ExploreContract.schema(type: "string")],
                description: "Returns generated signed invitation artifacts or a denial/failure string."
            ),
            permissions: ["-w--"],
            required: false,
            description: .string("Generates signed invitation artifacts for pending or existing invitation records without auto-accepting anyone.")
        )

        await registerExploreContract(
            requester: requester,
            key: "audience.generateInvitationAcceptance",
            method: .set,
            input: Self.invitationArtifactSchema(),
            returns: ExploreContract.oneOfSchema(
                options: [Self.invitationAcceptanceSchema(), ExploreContract.schema(type: "string")],
                description: "Returns a signed invitation acceptance proof or a denial/failure string."
            ),
            permissions: ["-w--"],
            required: false,
            description: .string("Lets the invited identity sign acceptance for a chat invitation artifact. This is intended for same-app or local proof generation before transport.")
        )

        await registerExploreContract(
            requester: requester,
            key: "audience.acceptInvitationArtifact",
            method: .set,
            input: ExploreContract.objectSchema(
                properties: [
                    "artifact": Self.invitationArtifactSchema(),
                    "acceptance": Self.invitationAcceptanceSchema()
                ],
                requiredKeys: ["artifact", "acceptance"],
                description: "A signed invitation artifact paired with a signed acceptance proof from the invited identity."
            ),
            returns: ExploreContract.oneOfSchema(
                options: [
                    ExploreContract.objectSchema(
                        properties: [
                            "status": ExploreContract.schema(type: "string"),
                            "idempotent": ExploreContract.schema(type: "bool"),
                            "invitationID": ExploreContract.schema(type: "string"),
                            "acceptanceID": ExploreContract.schema(type: "string"),
                            "audience": Self.audienceStateSchema(),
                            "invitation": Self.invitationSchema()
                        ],
                        requiredKeys: ["status", "idempotent", "invitationID", "acceptanceID", "invitation"],
                        description: "Successful proof-based invitation acceptance response."
                    ),
                    ExploreContract.schema(type: "string")
                ],
                description: "Returns the updated invitation state or a denial/failure string."
            ),
            permissions: ["-w--"],
            required: false,
            description: .string("Only the proven invitee or owner may submit both signatures for the current chat invitation.")
        )

        for (key, statusDescription) in [
            ("audience.acceptInvites", "Marks invitation records as accepted and resolves them as explicit recipients."),
            ("audience.declineInvites", "Marks invitation records as declined so they are excluded from resolved recipients."),
            ("audience.revokeInvites", "Marks invitation records as revoked and removes them from resolved recipients.")
        ] {
            await registerExploreContract(
                requester: requester,
                key: key,
                method: .set,
                input: ExploreContract.oneOfSchema(
                    options: [
                        .null,
                        ExploreContract.listSchema(item: ExploreContract.schema(type: "string")),
                        ExploreContract.listSchema(item: ExploreContract.schema(type: "object"))
                    ],
                    description: "Optional target list. Null or an empty list applies to all invitation records; unsupported shapes fail closed."
                ),
                returns: ExploreContract.oneOfSchema(
                    options: [Self.audienceStateSchema(), ExploreContract.schema(type: "string")],
                    description: "Returns the updated audience state or a denial/failure string."
                ),
                permissions: ["-w--"],
                required: false,
                description: .string(statusDescription)
            )
        }

        await registerExploreContract(
            requester: requester,
            key: "audience.removeContextMembers",
            method: .set,
            input: ExploreContract.oneOfSchema(
                options: [
                    .null,
                    ExploreContract.listSchema(item: ExploreContract.schema(type: "string")),
                    ExploreContract.listSchema(item: ExploreContract.schema(type: "object"))
                ],
                description: "Optional target list. Null or an empty list removes every non-owner context member; unsupported shapes fail closed."
            ),
            returns: ExploreContract.oneOfSchema(
                options: [Self.audienceStateSchema(), ExploreContract.schema(type: "string")],
                description: "Returns the updated audience state or a denial/failure string."
            ),
            permissions: ["-w--"],
            required: false,
            description: .string("Owner only. Removes members, their invitations and their context participation for every key under each selected UUID.")
        )

        await registerExploreContract(
            requester: requester,
            key: "audience.clearInvites",
            method: .set,
            input: ExploreContract.oneOfSchema(
                options: [.null, ExploreContract.schema(type: "bool"), ExploreContract.schema(type: "object")],
                description: "Accepts null, bool, or object trigger payloads; unsupported shapes fail closed."
            ),
            returns: ExploreContract.oneOfSchema(
                options: [Self.audienceStateSchema(), ExploreContract.schema(type: "string")],
                description: "Returns the updated audience state or a denial/failure string."
            ),
            permissions: ["-w--"],
            required: false,
            description: .string("Clears explicit invitees while leaving the audience mode unchanged.")
        )

        for key in ["messages", "participants", "members"] {
            await registerExploreContract(
                requester: requester,
                key: key,
                method: .get,
                input: .null,
                returns: ExploreContract.oneOfSchema(
                    options: [
                        key == "messages"
                            ? ExploreContract.listSchema(item: Self.messageSchema())
                            : ExploreContract.listSchema(item: Self.participantSchema()),
                        ExploreContract.schema(type: "string")
                    ],
                    description: "Returns the requested chat collection or a denial/failure string."
                ),
                permissions: ["r---"],
                required: false,
                description: .string(
                    key == "messages"
                        ? "Lists persisted chat messages in display-ready form."
                        : "Lists chat participants in display-ready form."
                )
            )
        }

        await registerExploreContract(
            requester: requester,
            key: "compose.body",
            method: .get,
            input: .null,
            returns: ExploreContract.schema(type: "string", description: "Current draft body for the requester."),
            permissions: ["r---"],
            required: false,
            description: .string("Returns the current composer body for the requester-scoped draft.")
        )

        await registerExploreContract(
            requester: requester,
            key: "compose.body",
            method: .set,
            input: ExploreContract.schema(type: "string", description: "Draft body text."),
            returns: ExploreContract.schema(type: "string", description: "Stored draft body."),
            permissions: ["-w--"],
            required: true,
            description: .string("Updates the requester-scoped draft body.")
        )

        await registerExploreContract(
            requester: requester,
            key: "compose.contentType",
            method: .get,
            input: .null,
            returns: ExploreContract.schema(type: "string", description: "Current draft content type."),
            permissions: ["r---"],
            required: false,
            description: .string("Returns the current composer content type for the requester-scoped draft.")
        )

        await registerExploreContract(
            requester: requester,
            key: "compose.contentType",
            method: .set,
            input: ExploreContract.schema(type: "string", description: "Requested format alias or MIME type."),
            returns: ExploreContract.schema(type: "string", description: "Normalized content type."),
            permissions: ["-w--"],
            required: true,
            description: .string("Normalizes and stores the draft content type for the requester.")
        )

        await registerExploreContract(
            requester: requester,
            key: "compose.availableFormats",
            method: .get,
            input: .null,
            returns: ExploreContract.oneOfSchema(
                options: [ExploreContract.listSchema(item: Self.formatSchema()), ExploreContract.schema(type: "string")],
                description: "Available composer formats or a denial/failure string."
            ),
            permissions: ["r---"],
            required: false,
            description: .string("Lists the available composer formats and their labels.")
        )

        await registerExploreContract(
            requester: requester,
            key: "compose.state",
            method: .get,
            input: .null,
            returns: ExploreContract.oneOfSchema(
                options: [Self.composerStateSchema(), ExploreContract.schema(type: "string")],
                description: "Returns the current composer state or a denial/failure string."
            ),
            permissions: ["r---"],
            required: false,
            description: .string("Returns detailed composer metadata including preview text, counts, and send hints.")
        )

        await registerExploreContract(
            requester: requester,
            key: "compose.previewRows",
            method: .get,
            input: .null,
            returns: ExploreContract.oneOfSchema(
                options: [ExploreContract.listSchema(item: Self.composerStateSchema()), ExploreContract.schema(type: "string")],
                description: "Returns a single-row preview list or a denial/failure string."
            ),
            permissions: ["r---"],
            required: false,
            description: .string("Returns composer preview rows suitable for skeleton/list rendering.")
        )

        for key in ["start", "stop"] {
            await registerExploreContract(
                requester: requester,
                key: key,
                method: .get,
                input: .null,
                returns: ExploreContract.schema(type: "string", description: "Operation status such as `ok` or `already running`."),
                permissions: ["rw--"],
                required: false,
                flowEffects: [ExploreContract.flowEffect(trigger: .get, topic: "chat.status", contentType: "object")],
                description: .string(
                    key == "start"
                        ? "Legacy compatibility alias that starts background chat event generation; prefer SET."
                        : "Legacy compatibility alias that stops background chat event generation; prefer SET."
                )
            )
            await registerExploreContract(
                requester: requester,
                key: key,
                method: .set,
                input: ExploreContract.oneOfSchema(
                    options: [.null, ExploreContract.schema(type: "bool"), ExploreContract.schema(type: "object")],
                    description: "Null, bool, or object trigger payload."
                ),
                returns: ExploreContract.schema(type: "string", description: "Operation status such as `ok` or `already running`."),
                permissions: ["-w--"],
                required: false,
                flowEffects: [ExploreContract.flowEffect(trigger: .set, topic: "chat.status", contentType: "object")],
                description: .string(key == "start" ? "Starts background chat event generation." : "Stops background chat event generation.")
            )
        }

        let sendResponse = ExploreContract.oneOfSchema(
            options: [Self.sendResponseSchema(), ExploreContract.schema(type: "string")],
            description: "Returns a sent message envelope or a string error/denial."
        )

        await registerExploreContract(
            requester: requester,
            key: "sendMessage",
            method: .set,
            input: Self.sendMessageInputSchema(),
            returns: sendResponse,
            permissions: ["-w--"],
            required: true,
            flowEffects: Self.messageFlowEffects(),
            description: .string("Creates and publishes a chat message from a string or object payload.")
        )

        await registerExploreContract(
            requester: requester,
            key: "addMessage",
            method: .set,
            input: Self.sendMessageInputSchema(),
            returns: sendResponse,
            permissions: ["-w--"],
            required: true,
            flowEffects: Self.messageFlowEffects(),
            description: .string("Alias for `sendMessage` that stores and publishes a chat message.")
        )

        await registerExploreContract(
            requester: requester,
            key: "sendComposedMessage",
            method: .set,
            input: ExploreContract.oneOfSchema(
                options: [.null, ExploreContract.schema(type: "bool"), ExploreContract.schema(type: "object")],
                description: "Payload is ignored; any value can trigger the composed send."
            ),
            returns: sendResponse,
            permissions: ["-w--"],
            required: false,
            flowEffects: Self.messageFlowEffects(),
            description: .string("Sends the requester-scoped draft message and clears the body on success.")
        )

        await registerExploreContract(
            requester: requester,
            key: "clearComposer",
            method: .set,
            input: ExploreContract.oneOfSchema(
                options: [.null, ExploreContract.schema(type: "bool"), ExploreContract.schema(type: "object")],
                description: "Payload is ignored; any value clears the composer."
            ),
            returns: ExploreContract.oneOfSchema(
                options: [Self.draftSchema(), ExploreContract.schema(type: "string")],
                description: "Returns the cleared draft or a denial/failure string."
            ),
            permissions: ["-w--"],
            required: false,
            description: .string("Clears the requester-scoped draft body while preserving the chosen content type.")
        )
    }

    private static func flowEffect(topic: String) -> ValueType {
        ExploreContract.flowEffect(trigger: .set, topic: topic, contentType: "object")
    }

    private static func messageFlowEffects() -> [ValueType] {
        [
            flowEffect(topic: "chat.message"),
            flowEffect(topic: "chat.participant"),
            flowEffect(topic: "chat.status")
        ]
    }

    private static func participantPresentationSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "schema": ExploreContract.schema(type: "string"),
                "kind": ExploreContract.schema(type: "string"),
                "text": ExploreContract.oneOfSchema(options: [
                    ExploreContract.schema(type: "string"),
                    .null
                ]),
                "styleRole": ExploreContract.schema(type: "string")
            ],
            requiredKeys: ["schema", "kind", "text", "styleRole"],
            description: "Display-only participant mark. It carries no authority, raw identifier, media, or cross-chat seed."
        )
    }

    private static func groupPresentationSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "schema": ExploreContract.schema(type: "string"),
                "kind": ExploreContract.schema(type: "string"),
                "marks": ExploreContract.listSchema(item: participantPresentationSchema()),
                "participantCount": ExploreContract.schema(type: "integer"),
                "visibleCount": ExploreContract.schema(type: "integer"),
                "overflowCount": ExploreContract.schema(type: "integer")
            ],
            requiredKeys: ["schema", "kind", "marks", "participantCount", "visibleCount", "overflowCount"],
            description: "Viewer-relative, conversation-scoped composite of at most three display-only participant marks."
        )
    }

    private static func messageSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "id": ExploreContract.schema(type: "string"),
                "topic": ExploreContract.schema(type: "string"),
                "createdAt": ExploreContract.schema(type: "string"),
                "ownerUUID": ExploreContract.schema(type: "string"),
                "ownerDisplayName": ExploreContract.schema(type: "string"),
                "ownerInitials": ExploreContract.schema(type: "string"),
                "ownerPresentation": participantPresentationSchema(),
                "content": ExploreContract.schema(type: "string"),
                "contentType": ExploreContract.schema(type: "string"),
                "preview": ExploreContract.schema(type: "string"),
                "formatLabel": ExploreContract.schema(type: "string"),
                "isMarkdown": ExploreContract.schema(type: "bool"),
                "cryptoState": ExploreContract.schema(type: "string"),
                "encryptedCompanionAvailable": ExploreContract.schema(type: "bool"),
                "crypto": messageCryptoSchema()
            ],
            requiredKeys: ["id", "content", "contentType", "ownerUUID", "createdAt"],
            description: "Display-ready chat message payload."
        )
    }

    private static func messageCryptoSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "state": ExploreContract.schema(type: "string"),
                "openStatus": ExploreContract.schema(type: "string"),
                "recipientCount": ExploreContract.schema(type: "integer"),
                "source": ExploreContract.schema(type: "string"),
                "persistedAt": ExploreContract.schema(type: "string"),
                "lastOpenedAt": ExploreContract.schema(type: "string"),
                "lastOpenRecipientUUID": ExploreContract.schema(type: "string"),
                "senderVerified": ExploreContract.schema(type: "bool"),
                "lastOpenError": ExploreContract.schema(type: "string")
            ],
            requiredKeys: ["state", "openStatus", "recipientCount"],
            description: "Per-message crypto rendering metadata."
        )
    }

    private static func participantSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "id": ExploreContract.schema(type: "string"),
                "displayName": ExploreContract.schema(type: "string"),
                "joinedAt": ExploreContract.schema(type: "string"),
                "lastSeenAt": ExploreContract.schema(type: "string"),
                "messageCount": ExploreContract.schema(type: "integer"),
                "lastAction": ExploreContract.schema(type: "string"),
                "presence": ExploreContract.schema(type: "string"),
                "initials": ExploreContract.schema(type: "string"),
                "presentation": participantPresentationSchema(),
                "presenceLabel": ExploreContract.schema(type: "string"),
                "messageCountLabel": ExploreContract.schema(type: "string"),
                "activitySummary": ExploreContract.schema(type: "string")
            ],
            requiredKeys: ["id", "displayName", "messageCount", "presence"],
            description: "Display-ready participant presence record."
        )
    }

    private static func formatSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "id": ExploreContract.schema(type: "string"),
                "label": ExploreContract.schema(type: "string"),
                "contentType": ExploreContract.schema(type: "string"),
                "description": ExploreContract.schema(type: "string")
            ],
            requiredKeys: ["id", "label", "contentType"],
            description: "Supported composer format option."
        )
    }

    private static func draftSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "body": ExploreContract.schema(type: "string"),
                "contentType": ExploreContract.schema(type: "string")
            ],
            requiredKeys: ["body", "contentType"],
            description: "Requester-scoped chat draft payload."
        )
    }

    private static func composerStateSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "id": ExploreContract.schema(type: "string"),
                "body": ExploreContract.schema(type: "string"),
                "contentType": ExploreContract.schema(type: "string"),
                "formatLabel": ExploreContract.schema(type: "string"),
                "formatDescription": ExploreContract.schema(type: "string"),
                "helperText": ExploreContract.schema(type: "string"),
                "placeholder": ExploreContract.schema(type: "string"),
                "previewRichText": ExploreContract.schema(type: "string"),
                "previewSummary": ExploreContract.schema(type: "string"),
                "characterCount": ExploreContract.schema(type: "integer"),
                "characterCountLabel": ExploreContract.schema(type: "string"),
                "lineCount": ExploreContract.schema(type: "integer"),
                "lineCountLabel": ExploreContract.schema(type: "string"),
                "isEmpty": ExploreContract.schema(type: "bool"),
                "isMarkdown": ExploreContract.schema(type: "bool"),
                "sendHint": ExploreContract.schema(type: "string")
            ],
            requiredKeys: ["id", "body", "contentType", "characterCount", "lineCount", "isEmpty"],
            description: "Detailed requester-scoped composer state."
        )
    }

    private static func statusDetailSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "summary": ExploreContract.schema(type: "string"),
                "topic": ExploreContract.schema(type: "string"),
                "messageCount": ExploreContract.schema(type: "integer"),
                "participantCount": ExploreContract.schema(type: "integer"),
                "messagesLimit": ExploreContract.schema(type: "integer"),
                "running": ExploreContract.schema(type: "bool"),
                "latestMessageAt": ExploreContract.schema(type: "string"),
                "latestMessagePreview": ExploreContract.schema(type: "string"),
                "latestMessageContentType": ExploreContract.schema(type: "string"),
                "latestMessageDisplayAt": ExploreContract.schema(type: "string"),
                "latestMessageRelativeAt": ExploreContract.schema(type: "string")
            ],
            requiredKeys: ["summary", "topic", "messageCount", "participantCount", "running"],
            description: "High-level chat status summary."
        )
    }

    private static func cryptoSuiteSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "id": ExploreContract.schema(type: "string"),
                "version": ExploreContract.schema(type: "integer"),
                "purpose": ExploreContract.schema(type: "string"),
                "contentAlgorithm": ExploreContract.schema(type: "string"),
                "keyAgreementAlgorithm": ExploreContract.schema(type: "string"),
                "keyWrappingAlgorithm": ExploreContract.schema(type: "string"),
                "signatureAlgorithm": ExploreContract.schema(type: "string"),
                "curveType": ExploreContract.schema(type: "string"),
                "requiresSenderSignature": ExploreContract.schema(type: "bool"),
                "supportsForwardSecrecy": ExploreContract.schema(type: "bool")
            ],
            requiredKeys: ["id", "version", "purpose", "contentAlgorithm", "keyWrappingAlgorithm", "requiresSenderSignature", "supportsForwardSecrecy"],
            description: "Versioned content-crypto suite description for chat payloads."
        )
    }

    private static func cryptoPolicySchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "version": ExploreContract.schema(type: "integer"),
                "preferredSuiteID": ExploreContract.schema(type: "string"),
                "acceptedSuiteIDs": ExploreContract.listSchema(item: ExploreContract.schema(type: "string")),
                "allowLegacyFallback": ExploreContract.schema(type: "bool"),
                "minimumRecipientCountForWrappedKeys": ExploreContract.schema(type: "integer")
            ],
            requiredKeys: ["version", "preferredSuiteID", "acceptedSuiteIDs", "allowLegacyFallback", "minimumRecipientCountForWrappedKeys"],
            description: "Declared chat crypto policy."
        )
    }

    private static func cryptoPersistencePolicySchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "mode": ExploreContract.schema(type: "string"),
                "modeLabel": ExploreContract.schema(type: "string"),
                "summary": ExploreContract.schema(type: "string"),
                "archivesSentEncryptedCompanions": ExploreContract.schema(type: "bool"),
                "draftEnvelopeCacheCount": ExploreContract.schema(type: "integer"),
                "encryptedMessageArchiveCount": ExploreContract.schema(type: "integer")
            ],
            requiredKeys: ["mode", "modeLabel", "summary", "archivesSentEncryptedCompanions", "draftEnvelopeCacheCount", "encryptedMessageArchiveCount"],
            description: "Policy describing how encrypted draft and sent-message envelopes are persisted."
        )
    }

    private static func cryptoMembershipSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "membershipVersion": ExploreContract.schema(type: "integer"),
                "fingerprint": ExploreContract.schema(type: "string"),
                "envelopeGeneration": ExploreContract.schema(type: "integer"),
                "recipientIdentityUUIDs": ExploreContract.listSchema(item: ExploreContract.schema(type: "string")),
                "recipientCount": ExploreContract.schema(type: "integer"),
                "audienceMode": ExploreContract.schema(type: "string"),
                "audienceModeLabel": ExploreContract.schema(type: "string"),
                "suiteID": ExploreContract.schema(type: "string"),
                "persistenceMode": ExploreContract.schema(type: "string"),
                "lastMembershipChangeAt": ExploreContract.schema(type: "string"),
                "lastMembershipChangeReason": ExploreContract.schema(type: "string")
            ],
            requiredKeys: ["membershipVersion", "fingerprint", "envelopeGeneration", "recipientIdentityUUIDs", "recipientCount", "audienceMode", "suiteID", "persistenceMode"],
            description: "Current resolved membership snapshot that envelope preparation should target."
        )
    }

    private static func rekeyCheckpointSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "membershipVersion": ExploreContract.schema(type: "integer"),
                "fingerprint": ExploreContract.schema(type: "string"),
                "recipientIdentityUUIDs": ExploreContract.listSchema(item: ExploreContract.schema(type: "string")),
                "recipientCount": ExploreContract.schema(type: "integer"),
                "audienceMode": ExploreContract.schema(type: "string"),
                "suiteID": ExploreContract.schema(type: "string"),
                "persistenceMode": ExploreContract.schema(type: "string"),
                "envelopeGeneration": ExploreContract.schema(type: "integer"),
                "updatedAt": ExploreContract.schema(type: "string"),
                "reason": ExploreContract.schema(type: "string")
            ],
            requiredKeys: ["membershipVersion", "fingerprint", "recipientIdentityUUIDs", "recipientCount", "audienceMode", "suiteID", "persistenceMode", "envelopeGeneration", "updatedAt", "reason"],
            description: "Last acknowledged rekey checkpoint for chat membership."
        )
    }

    private static func cryptoRekeyStatusSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "rekeyRequired": ExploreContract.schema(type: "bool"),
                "summary": ExploreContract.schema(type: "string"),
                "membershipVersion": ExploreContract.schema(type: "integer"),
                "currentEnvelopeGeneration": ExploreContract.schema(type: "integer"),
                "currentFingerprint": ExploreContract.schema(type: "string"),
                "lastRekeyFingerprint": ExploreContract.schema(type: "string"),
                "lastRekeyAt": ExploreContract.schema(type: "string"),
                "lastRekeyReason": ExploreContract.schema(type: "string"),
                "lastRekeyMembershipVersion": ExploreContract.schema(type: "integer"),
                "lastRekeyEnvelopeGeneration": ExploreContract.schema(type: "integer"),
                "currentMembership": cryptoMembershipSchema(),
                "lastRekeyCheckpoint": rekeyCheckpointSchema()
            ],
            requiredKeys: ["rekeyRequired", "summary", "membershipVersion", "currentEnvelopeGeneration", "currentFingerprint", "currentMembership"],
            description: "Advisory status indicating whether membership changed since the latest acknowledged rekey checkpoint."
        )
    }

    private static func cryptoStateSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "status": ExploreContract.schema(type: "string"),
                "summary": ExploreContract.schema(type: "string"),
                "encryptionEnabled": ExploreContract.schema(type: "bool"),
                "bootstrapOnly": ExploreContract.schema(type: "bool"),
                "envelopePreparationAvailable": ExploreContract.schema(type: "bool"),
                "envelopeOpenAvailable": ExploreContract.schema(type: "bool"),
                "draftEnvelopeCacheCount": ExploreContract.schema(type: "integer"),
                "encryptedMessageArchiveCount": ExploreContract.schema(type: "integer"),
                "rekeyRequired": ExploreContract.schema(type: "bool"),
                "rekeySummary": ExploreContract.schema(type: "string"),
                "membershipVersion": ExploreContract.schema(type: "integer"),
                "currentEnvelopeGeneration": ExploreContract.schema(type: "integer"),
                "lastMembershipChangeAt": ExploreContract.schema(type: "string"),
                "lastMembershipChangeReason": ExploreContract.schema(type: "string"),
                "lastRekeyAt": ExploreContract.schema(type: "string"),
                "preferredSuiteID": ExploreContract.schema(type: "string"),
                "preferredSuite": cryptoSuiteSchema(),
                "policy": cryptoPolicySchema(),
                "persistencePolicy": cryptoPersistencePolicySchema(),
                "membership": cryptoMembershipSchema(),
                "rekeyStatus": cryptoRekeyStatusSchema(),
                "supportedSuites": ExploreContract.listSchema(item: cryptoSuiteSchema()),
                "recipientCount": ExploreContract.schema(type: "integer"),
                "audienceMode": ExploreContract.schema(type: "string"),
                "audienceModeLabel": ExploreContract.schema(type: "string"),
                "supportsForwardSecrecy": ExploreContract.schema(type: "bool"),
                "requiresSenderSignature": ExploreContract.schema(type: "bool")
            ],
            requiredKeys: ["status", "summary", "encryptionEnabled", "bootstrapOnly", "preferredSuiteID", "policy", "supportedSuites"],
            description: "Current chat content-crypto bootstrap state."
        )
    }

    private static func audienceRecipientSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "identityUUID": ExploreContract.schema(type: "string"),
                "displayName": ExploreContract.schema(type: "string"),
                "presentation": participantPresentationSchema(),
                "source": ExploreContract.schema(type: "string"),
                "isOwner": ExploreContract.schema(type: "bool"),
                "hasKeyAgreementKey": ExploreContract.schema(type: "bool"),
                "hasSigningKey": ExploreContract.schema(type: "bool")
            ],
            requiredKeys: ["identityUUID", "displayName", "source", "isOwner", "hasKeyAgreementKey", "hasSigningKey"],
            description: "Resolved audience recipient and how it entered the chat audience."
        )
    }

    private static func invitationSchema() -> ValueType {
        let group = ExploreContract.objectSchema(properties: [
            "identityUUID": ExploreContract.schema(type: "string"),
            "groupID": ExploreContract.schema(type: "string"),
            "signingKeyFingerprint": ExploreContract.schema(type: "string"),
            "status": ExploreContract.schema(type: "string")
        ], requiredKeys: ["identityUUID", "groupID", "signingKeyFingerprint", "status"])
        let delivery = ExploreContract.objectSchema(
            properties: [
                "identityUUID": ExploreContract.schema(type: "string"),
                "groupID": ExploreContract.schema(type: "string"),
                "signingKeyFingerprint": ExploreContract.schema(type: "string"),
                "displayName": ExploreContract.schema(type: "string"),
                "status": ExploreContract.schema(type: "string"),
                "statusLabel": ExploreContract.schema(type: "string"),
                "source": ExploreContract.schema(type: "string"),
                "createdAt": ExploreContract.schema(type: "string"),
                "updatedAt": ExploreContract.schema(type: "string"),
                "isResolvedRecipient": ExploreContract.schema(type: "bool"),
                "hasKeyAgreementKey": ExploreContract.schema(type: "bool"),
                "hasSigningKey": ExploreContract.schema(type: "bool"),
                "artifactAvailable": ExploreContract.schema(type: "bool"),
                "artifactInvitationID": ExploreContract.schema(type: "string"),
                "artifactIssuedAt": ExploreContract.schema(type: "string"),
                "artifactExpiresAt": ExploreContract.schema(type: "string"),
                "artifactState": ExploreContract.schema(type: "string"),
                "artifactAcceptanceAllowed": ExploreContract.schema(type: "bool"),
                "artifactConsumedAt": ExploreContract.schema(type: "string"),
                "proofBackedAcceptance": ExploreContract.schema(type: "bool"),
                "acceptanceAvailable": ExploreContract.schema(type: "bool"),
                "acceptanceID": ExploreContract.schema(type: "string"),
                "acceptanceCreatedAt": ExploreContract.schema(type: "string")
            ],
            requiredKeys: ["identityUUID", "displayName", "status", "source", "createdAt", "updatedAt", "isResolvedRecipient"],
            description: "Explicit chat invitation record with lifecycle status."
        )
        return ExploreContract.oneOfSchema(options: [delivery, group])
    }

    private static func invitationArtifactProofSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "type": ExploreContract.schema(type: "string"),
                "byIdentityUUID": ExploreContract.schema(type: "string"),
                "algorithm": ExploreContract.schema(type: "string"),
                "curveType": ExploreContract.schema(type: "string"),
                "signature": ExploreContract.schema(type: "data")
            ],
            requiredKeys: ["type", "byIdentityUUID", "algorithm", "curveType"],
            description: "Signature proof over a chat invitation artifact."
        )
    }

    private static func invitationArtifactSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "version": ExploreContract.schema(type: "integer"),
                "invitationID": ExploreContract.schema(type: "string"),
                "purpose": ExploreContract.schema(type: "string"),
                "chatCellUUID": ExploreContract.schema(type: "string"),
                "topic": ExploreContract.schema(type: "string"),
                "audienceMode": ExploreContract.schema(type: "string"),
                "suiteID": ExploreContract.schema(type: "string"),
                "persistenceMode": ExploreContract.schema(type: "string"),
                "inviterIdentity": identityPublicKeyDescriptorSchema(),
                "invitedIdentity": identityPublicKeyDescriptorSchema(),
                "createdAt": ExploreContract.schema(type: "string"),
                "expiresAt": ExploreContract.schema(type: "string"),
                "nonce": ExploreContract.schema(type: "data"),
                "proof": invitationArtifactProofSchema()
            ],
            requiredKeys: ["version", "invitationID", "purpose", "chatCellUUID", "topic", "audienceMode", "suiteID", "persistenceMode", "inviterIdentity", "invitedIdentity", "createdAt", "expiresAt", "nonce"],
            description: "Signed artifact representing a transfer-ready chat invitation."
        )
    }

    private static func invitationArtifactInspectionSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "state": ExploreContract.schema(type: "string"),
                "acceptanceAllowed": ExploreContract.schema(type: "bool"),
                "invitationID": ExploreContract.schema(type: "string"),
                "chatCellUUID": ExploreContract.schema(type: "string"),
                "invitedIdentityUUID": ExploreContract.schema(type: "string"),
                "recordFound": ExploreContract.schema(type: "bool"),
                "recordStatus": ExploreContract.schema(type: "string"),
                "currentInvitationID": ExploreContract.schema(type: "string"),
                "currentArtifactIssuedAt": ExploreContract.schema(type: "string"),
                "currentArtifactExpiresAt": ExploreContract.schema(type: "string"),
                "consumedAt": ExploreContract.schema(type: "string"),
                "acceptanceID": ExploreContract.schema(type: "string"),
                "reason": ExploreContract.schema(type: "string")
            ],
            requiredKeys: ["state", "acceptanceAllowed", "invitationID", "chatCellUUID", "invitedIdentityUUID", "recordFound", "reason"],
            description: "Inspection result for whether a chat invitation artifact is still current, usable, or superseded."
        )
    }

    private static func invitationArtifactLedgerSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "invitationID": ExploreContract.schema(type: "string"),
                "invitedIdentityUUID": ExploreContract.schema(type: "string"),
                "artifactHash": ExploreContract.schema(type: "data"),
                "createdAt": ExploreContract.schema(type: "string"),
                "expiresAt": ExploreContract.schema(type: "string"),
                "state": ExploreContract.schema(type: "string"),
                "acceptanceAllowed": ExploreContract.schema(type: "bool"),
                "recordStatus": ExploreContract.schema(type: "string"),
                "acceptanceID": ExploreContract.schema(type: "string"),
                "consumedAt": ExploreContract.schema(type: "string"),
                "supersededByInvitationID": ExploreContract.schema(type: "string"),
                "supersededAt": ExploreContract.schema(type: "string"),
                "lastUpdatedAt": ExploreContract.schema(type: "string"),
                "reason": ExploreContract.schema(type: "string")
            ],
            requiredKeys: ["invitationID", "invitedIdentityUUID", "artifactHash", "createdAt", "expiresAt", "state", "acceptanceAllowed", "lastUpdatedAt", "reason"],
            description: "Durable invitation artifact inspection record persisted by the chat cell."
        )
    }

    private static func invitationAcceptanceProofSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "type": ExploreContract.schema(type: "string"),
                "byIdentityUUID": ExploreContract.schema(type: "string"),
                "algorithm": ExploreContract.schema(type: "string"),
                "curveType": ExploreContract.schema(type: "string"),
                "signature": ExploreContract.schema(type: "data")
            ],
            requiredKeys: ["type", "byIdentityUUID", "algorithm", "curveType"],
            description: "Signature proof over chat invitation acceptance."
        )
    }

    private static func invitationAcceptanceSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "version": ExploreContract.schema(type: "integer"),
                "acceptanceID": ExploreContract.schema(type: "string"),
                "purpose": ExploreContract.schema(type: "string"),
                "invitationID": ExploreContract.schema(type: "string"),
                "invitationHash": ExploreContract.schema(type: "data"),
                "chatCellUUID": ExploreContract.schema(type: "string"),
                "inviterIdentityUUID": ExploreContract.schema(type: "string"),
                "inviteeIdentity": identityPublicKeyDescriptorSchema(),
                "inviteeKeyAgreementKey": ExploreContract.schema(type: "data"),
                "createdAt": ExploreContract.schema(type: "string"),
                "nonce": ExploreContract.schema(type: "data"),
                "proof": invitationAcceptanceProofSchema()
            ],
            requiredKeys: ["version", "acceptanceID", "purpose", "invitationID", "invitationHash", "chatCellUUID", "inviterIdentityUUID", "inviteeIdentity", "createdAt", "nonce"],
            description: "Signed acceptance for a chat invitation artifact."
        )
    }

    private static func audienceStateSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "mode": ExploreContract.schema(type: "string"),
                "modeLabel": ExploreContract.schema(type: "string"),
                "summary": ExploreContract.schema(type: "string"),
                "inheritedRecipients": ExploreContract.listSchema(item: audienceRecipientSchema()),
                "invitedRecipients": ExploreContract.listSchema(item: audienceRecipientSchema()),
                "resolvedRecipients": ExploreContract.listSchema(item: audienceRecipientSchema()),
                "groupPresentation": groupPresentationSchema(),
                "invitations": ExploreContract.listSchema(item: invitationSchema()),
                "invitationLedgerCount": ExploreContract.schema(type: "integer"),
                "inheritedCount": ExploreContract.schema(type: "integer"),
                "invitedCount": ExploreContract.schema(type: "integer"),
                "resolvedCount": ExploreContract.schema(type: "integer"),
                "invitationCount": ExploreContract.schema(type: "integer"),
                "pendingInviteCount": ExploreContract.schema(type: "integer"),
                "acceptedInviteCount": ExploreContract.schema(type: "integer"),
                "declinedInviteCount": ExploreContract.schema(type: "integer"),
                "revokedInviteCount": ExploreContract.schema(type: "integer"),
                "supportsContextMembers": ExploreContract.schema(type: "bool"),
                "supportsExplicitInvites": ExploreContract.schema(type: "bool"),
                "defaultForEmbeddedComponent": ExploreContract.schema(type: "string"),
                "assistantHint": ExploreContract.schema(type: "string")
            ],
            requiredKeys: ["mode", "inheritedRecipients", "groupPresentation"],
            description: "Audience presentation. Only the owner receives invitation records and resolved recipients."
        )
    }

    private static func chatStateSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "topic": ExploreContract.schema(type: "string"),
                "status": ExploreContract.schema(type: "string"),
                "statusDetail": statusDetailSchema(),
                "messages": ExploreContract.listSchema(item: messageSchema()),
                "participants": ExploreContract.listSchema(item: participantSchema()),
                "members": ExploreContract.listSchema(item: participantSchema()),
                "audience": audienceStateSchema(),
                "messageCount": ExploreContract.schema(type: "integer"),
                "participantCount": ExploreContract.schema(type: "integer"),
                "messagesLimit": ExploreContract.schema(type: "integer"),
                "running": ExploreContract.schema(type: "bool"),
                "composer": composerStateSchema(),
                "crypto": cryptoStateSchema(),
                "availableFormats": ExploreContract.listSchema(item: formatSchema())
            ],
            requiredKeys: ["topic", "status", "messages", "participants", "composer"],
            description: "Full chat cell state snapshot."
        )
    }

    private static func recipientDescriptorSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "identityUUID": ExploreContract.schema(type: "string"),
                "displayName": ExploreContract.schema(type: "string"),
                "role": ExploreContract.schema(type: "string"),
                "keyID": ExploreContract.schema(type: "string"),
                "algorithm": ExploreContract.schema(type: "string"),
                "curveType": ExploreContract.schema(type: "string"),
                "publicKeyBase64": ExploreContract.schema(type: "string")
            ],
            requiredKeys: ["identityUUID", "displayName", "role", "keyID", "algorithm", "curveType", "publicKeyBase64"],
            description: "Recipient encryption key descriptor."
        )
    }

    private static func identityPublicKeyDescriptorSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "uuid": ExploreContract.schema(type: "string"),
                "displayName": ExploreContract.schema(type: "string"),
                "publicKey": ExploreContract.schema(type: "data"),
                "algorithm": ExploreContract.schema(type: "string"),
                "curveType": ExploreContract.schema(type: "string")
            ],
            requiredKeys: ["uuid", "publicKey", "algorithm", "curveType"],
            description: "Public signing key descriptor for an identity."
        )
    }

    private static func wrappedRecipientSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "recipientIdentityUUID": ExploreContract.schema(type: "string"),
                "recipientKeyID": ExploreContract.schema(type: "string"),
                "algorithm": ExploreContract.schema(type: "string"),
                "recipientCurveType": ExploreContract.schema(type: "string"),
                "recipientAlgorithm": ExploreContract.schema(type: "string"),
                "wrappedKeyMaterialBase64": ExploreContract.schema(type: "string"),
                "ephemeralPublicKeyBase64": ExploreContract.schema(type: "string")
            ],
            requiredKeys: ["recipientKeyID", "algorithm", "wrappedKeyMaterialBase64"],
            description: "Wrapped content-key descriptor for one recipient."
        )
    }

    private static func encryptedEnvelopeHeaderSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "version": ExploreContract.schema(type: "integer"),
                "suiteID": ExploreContract.schema(type: "string"),
                "contentAlgorithm": ExploreContract.schema(type: "string"),
                "keyWrappingAlgorithm": ExploreContract.schema(type: "string"),
                "senderKeyID": ExploreContract.schema(type: "string"),
                "createdAt": ExploreContract.schema(type: "string"),
                "keyID": ExploreContract.schema(type: "string"),
                "envelopeGeneration": ExploreContract.schema(type: "integer"),
                "associatedDataContext": ExploreContract.schema(type: "string"),
                "recipientKeys": ExploreContract.listSchema(item: wrappedRecipientSchema())
            ],
            requiredKeys: ["version", "suiteID", "contentAlgorithm", "keyWrappingAlgorithm", "createdAt", "recipientKeys"],
            description: "Encrypted content envelope header."
        )
    }

    private static func encryptedEnvelopeSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "header": encryptedEnvelopeHeaderSchema(),
                "combinedCiphertextBase64": ExploreContract.schema(type: "string"),
                "senderSignatureBase64": ExploreContract.schema(type: "string")
            ],
            requiredKeys: ["header", "combinedCiphertextBase64"],
            description: "Encrypted content envelope."
        )
    }

    private static func openEnvelopeInputSchema() -> ValueType {
        let identityReference = ExploreContract.oneOfSchema(
            options: [
                ExploreContract.schema(type: "identity"),
                ExploreContract.schema(type: "object")
            ],
            description: "Native or JSON identity reference."
        )
        let metadata: Object = [
            "messageID": ExploreContract.schema(type: "string"),
            "senderIdentity": identityReference,
            "senderIdentityUUID": ExploreContract.schema(type: "string"),
            "recipientIdentity": identityReference,
            "recipientIdentityUUID": ExploreContract.schema(type: "string")
        ]
        var directProperties = metadata
        directProperties["header"] = encryptedEnvelopeHeaderSchema()
        directProperties["combinedCiphertextBase64"] = ExploreContract.schema(type: "string")
        directProperties["senderSignatureBase64"] = ExploreContract.schema(type: "string")
        var wrappedProperties = metadata
        wrappedProperties["envelope"] = encryptedEnvelopeSchema()
        return ExploreContract.oneOfSchema(
            options: [
                ExploreContract.objectSchema(
                    properties: directProperties,
                    requiredKeys: ["header", "combinedCiphertextBase64"]
                ),
                ExploreContract.objectSchema(
                    properties: wrappedProperties,
                    requiredKeys: ["envelope"]
                )
            ],
            description: "Direct or wrapped encrypted envelope. Any recipient reference must match the proved requester."
        )
    }

    private static func preparedEnvelopeSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "status": ExploreContract.schema(type: "string"),
                "senderIdentityUUID": ExploreContract.schema(type: "string"),
                "senderDisplayName": ExploreContract.schema(type: "string"),
                "contentType": ExploreContract.schema(type: "string"),
                "recipientCount": ExploreContract.schema(type: "integer"),
                "recipients": ExploreContract.listSchema(item: recipientDescriptorSchema()),
                "envelopeGeneration": ExploreContract.schema(type: "integer"),
                "header": encryptedEnvelopeHeaderSchema(),
                "combinedCiphertextBase64": ExploreContract.schema(type: "string"),
                "senderSignatureBase64": ExploreContract.schema(type: "string"),
                "updatedAt": ExploreContract.schema(type: "string")
            ],
            requiredKeys: ["status", "senderIdentityUUID", "contentType", "recipientCount", "recipients", "header", "combinedCiphertextBase64"],
            description: "Prepared encrypted content envelope preview."
        )
    }

    private static func persistedEncryptedMessageSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "messageID": ExploreContract.schema(type: "string"),
                "senderIdentityUUID": ExploreContract.schema(type: "string"),
                "senderDisplayName": ExploreContract.schema(type: "string"),
                "contentType": ExploreContract.schema(type: "string"),
                "topic": ExploreContract.schema(type: "string"),
                "recipientCount": ExploreContract.schema(type: "integer"),
                "recipients": ExploreContract.listSchema(item: recipientDescriptorSchema()),
                "envelopeGeneration": ExploreContract.schema(type: "integer"),
                "header": encryptedEnvelopeHeaderSchema(),
                "combinedCiphertextBase64": ExploreContract.schema(type: "string"),
                "senderSignatureBase64": ExploreContract.schema(type: "string"),
                "source": ExploreContract.schema(type: "string"),
                "persistedAt": ExploreContract.schema(type: "string"),
                "openStatus": ExploreContract.schema(type: "string"),
                "lastOpenedAt": ExploreContract.schema(type: "string"),
                "lastOpenRecipientUUID": ExploreContract.schema(type: "string"),
                "senderVerified": ExploreContract.schema(type: "bool"),
                "lastOpenError": ExploreContract.schema(type: "string")
            ],
            requiredKeys: ["messageID", "senderIdentityUUID", "contentType", "recipientCount", "recipients", "header", "combinedCiphertextBase64", "source", "persistedAt", "openStatus"],
            description: "Persisted encrypted companion-envelope record for a sent chat message."
        )
    }

    private static func openedEnvelopeSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "status": ExploreContract.schema(type: "string"),
                "recipientIdentityUUID": ExploreContract.schema(type: "string"),
                "recipientKeyID": ExploreContract.schema(type: "string"),
                "senderIdentityUUID": ExploreContract.schema(type: "string"),
                "senderVerified": ExploreContract.schema(type: "bool"),
                "suiteID": ExploreContract.schema(type: "string"),
                "envelopeGeneration": ExploreContract.schema(type: "integer"),
                "associatedDataContext": ExploreContract.schema(type: "string"),
                "contentType": ExploreContract.schema(type: "string"),
                "topic": ExploreContract.schema(type: "string"),
                "plaintext": ExploreContract.schema(type: "string"),
                "plaintextBase64": ExploreContract.schema(type: "string")
            ],
            requiredKeys: ["status", "recipientIdentityUUID", "recipientKeyID", "senderVerified", "suiteID", "plaintextBase64"],
            description: "Opened and verified encrypted envelope payload."
        )
    }

    private static func sendMessageInputSchema() -> ValueType {
        ExploreContract.oneOfSchema(
            options: [
                ExploreContract.schema(type: "string", description: "Shortcut body text."),
                ExploreContract.objectSchema(
                    properties: [
                        "content": ExploreContract.schema(type: "string"),
                        "body": ExploreContract.schema(type: "string"),
                        "text": ExploreContract.schema(type: "string"),
                        "topic": ExploreContract.schema(type: "string"),
                        "contentType": ExploreContract.schema(type: "string"),
                        "format": ExploreContract.schema(type: "string")
                    ],
                    description: "Message payload object."
                )
            ],
            description: "Accepts either a raw message string or a message object."
        )
    }

    private static func sendResponseSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "status": ExploreContract.schema(type: "string"),
                "message": messageSchema(),
                "messageCount": ExploreContract.schema(type: "integer"),
                "participantCount": ExploreContract.schema(type: "integer")
            ],
            requiredKeys: ["status", "message", "messageCount", "participantCount"],
            description: "Successful chat send response."
        )
    }

    private static func contentCryptoSuiteObject(_ suite: ContentCryptoSuite) -> Object {
        var object: Object = [
            "id": .string(suite.id),
            "version": .integer(suite.version),
            "purpose": .string(suite.purpose.rawValue),
            "contentAlgorithm": .string(suite.contentAlgorithm.rawValue),
            "keyWrappingAlgorithm": .string(suite.keyWrappingAlgorithm.rawValue),
            "requiresSenderSignature": .bool(suite.requiresSenderSignature),
            "supportsForwardSecrecy": .bool(suite.supportsForwardSecrecy)
        ]

        object["keyAgreementAlgorithm"] = suite.keyAgreementAlgorithm.map { .string($0.rawValue) } ?? .null
        object["signatureAlgorithm"] = suite.signatureAlgorithm.map { .string($0.rawValue) } ?? .null
        object["curveType"] = suite.curveType.map { .string($0.rawValue) } ?? .null
        return object
    }

    private static func contentCryptoPolicyObject() -> Object {
        [
            "version": .integer(contentCryptoPolicy.version),
            "preferredSuiteID": .string(contentCryptoPolicy.preferredSuiteID),
            "acceptedSuiteIDs": .list(contentCryptoPolicy.acceptedSuiteIDs.map(ValueType.string)),
            "allowLegacyFallback": .bool(contentCryptoPolicy.allowLegacyFallback),
            "minimumRecipientCountForWrappedKeys": .integer(contentCryptoPolicy.minimumRecipientCountForWrappedKeys)
        ]
    }

    private static func recipientDescriptorObject(_ descriptor: IdentityRolePublicKeyDescriptor) -> Object {
        [
            "identityUUID": .string(descriptor.identityUUID),
            "displayName": .string(descriptor.displayName),
            "role": .string(descriptor.role.rawValue),
            "keyID": .string(descriptor.keyID),
            "algorithm": .string(descriptor.algorithm.rawValue),
            "curveType": .string(descriptor.curveType.rawValue),
            "publicKeyBase64": .string(descriptor.publicKey.base64EncodedString())
        ]
    }

    private static func identityPublicKeyDescriptorObject(_ descriptor: IdentityPublicKeyDescriptor) -> Object {
        [
            "uuid": .string(descriptor.uuid),
            "displayName": descriptor.displayName.map(ValueType.string) ?? .null,
            "publicKey": .data(descriptor.publicKey),
            "algorithm": .string(descriptor.algorithm.rawValue),
            "curveType": .string(descriptor.curveType.rawValue)
        ]
    }

    private static func invitationArtifactObject(_ artifact: ChatInvitationArtifact) -> Object {
        [
            "version": .integer(artifact.version),
            "invitationID": .string(artifact.invitationID),
            "purpose": .string(artifact.purpose),
            "chatCellUUID": .string(artifact.chatCellUUID),
            "topic": .string(artifact.topic),
            "audienceMode": .string(artifact.audienceMode),
            "suiteID": .string(artifact.suiteID),
            "persistenceMode": .string(artifact.persistenceMode),
            "inviterIdentity": .object(Self.identityPublicKeyDescriptorObject(artifact.inviterIdentity)),
            "invitedIdentity": .object(Self.identityPublicKeyDescriptorObject(artifact.invitedIdentity)),
            "createdAt": .string(artifact.createdAt),
            "expiresAt": .string(artifact.expiresAt),
            "nonce": .data(artifact.nonce),
            "proof": artifact.proof.map { proof in
                .object([
                    "type": .string(proof.type),
                    "byIdentityUUID": .string(proof.byIdentityUUID),
                    "algorithm": .string(proof.algorithm.rawValue),
                    "curveType": .string(proof.curveType.rawValue),
                    "signature": proof.signature.map(ValueType.data) ?? .null
                ])
            } ?? .null
        ]
    }

    private static func invitationAcceptanceObject(_ acceptance: ChatInvitationAcceptance) -> Object {
        [
            "version": .integer(acceptance.version),
            "acceptanceID": .string(acceptance.acceptanceID),
            "purpose": .string(acceptance.purpose),
            "invitationID": .string(acceptance.invitationID),
            "invitationHash": .data(acceptance.invitationHash),
            "chatCellUUID": .string(acceptance.chatCellUUID),
            "inviterIdentityUUID": .string(acceptance.inviterIdentityUUID),
            "inviteeIdentity": .object(Self.identityPublicKeyDescriptorObject(acceptance.inviteeIdentity)),
            "inviteeKeyAgreementKey": acceptance.inviteeKeyAgreementKey.map(ValueType.data) ?? .null,
            "createdAt": .string(acceptance.createdAt),
            "nonce": .data(acceptance.nonce),
            "proof": acceptance.proof.map { proof in
                .object([
                    "type": .string(proof.type),
                    "byIdentityUUID": .string(proof.byIdentityUUID),
                    "algorithm": .string(proof.algorithm.rawValue),
                    "curveType": .string(proof.curveType.rawValue),
                    "signature": proof.signature.map(ValueType.data) ?? .null
                ])
            } ?? .null
        ]
    }

    private static func encryptedEnvelopeHeaderObject(_ header: EncryptedContentEnvelopeHeader) -> Object {
        [
            "version": .integer(header.version),
            "suiteID": .string(header.suiteID),
            "contentAlgorithm": .string(header.contentAlgorithm.rawValue),
            "keyWrappingAlgorithm": .string(header.keyWrappingAlgorithm.rawValue),
            "senderKeyID": header.senderKeyID.map(ValueType.string) ?? .null,
            "createdAt": .string(header.createdAt),
            "keyID": header.keyID.map(ValueType.string) ?? .null,
            "envelopeGeneration": header.envelopeGeneration.map(ValueType.integer) ?? .null,
            "associatedDataContext": header.associatedDataContext.map(ValueType.string) ?? .null,
            "recipientKeys": .list(header.recipientKeys.map { descriptor in
                .object([
                    "recipientIdentityUUID": descriptor.recipientIdentityUUID.map(ValueType.string) ?? .null,
                    "recipientKeyID": .string(descriptor.recipientKeyID),
                    "algorithm": .string(descriptor.algorithm.rawValue),
                    "recipientCurveType": descriptor.recipientCurveType.map { .string($0.rawValue) } ?? .null,
                    "recipientAlgorithm": descriptor.recipientAlgorithm.map { .string($0.rawValue) } ?? .null,
                    "wrappedKeyMaterialBase64": .string(descriptor.wrappedKeyMaterial.base64EncodedString()),
                    "ephemeralPublicKeyBase64": descriptor.ephemeralPublicKey.map { .string($0.base64EncodedString()) } ?? .null
                ])
            })
        ]
    }

    private static func preparedEnvelopeDraftObject(_ record: PreparedEnvelopeDraftRecord) -> Object {
        [
            "status": .string("prepared"),
            "senderIdentityUUID": .string(record.senderIdentityUUID),
            "senderDisplayName": .string(record.senderDisplayName),
            "contentType": .string(record.contentType),
            "recipientCount": .integer(record.recipients.count),
            "recipients": .list(record.recipients.map { .object(Self.recipientDescriptorObject($0)) }),
            "envelopeGeneration": record.envelope.header.envelopeGeneration.map(ValueType.integer) ?? .null,
            "header": .object(Self.encryptedEnvelopeHeaderObject(record.envelope.header)),
            "combinedCiphertextBase64": .string(record.envelope.combinedCiphertext.base64EncodedString()),
            "senderSignatureBase64": record.envelope.senderSignature.map { .string($0.base64EncodedString()) } ?? .null,
            "updatedAt": .string(record.updatedAt)
        ]
    }

    private static func persistedEncryptedMessageSummaryObject(_ record: PersistedEncryptedMessageRecord) -> Object {
        [
            "state": .string("encryptedCompanionAvailable"),
            "openStatus": .string(record.openStatus),
            "recipientCount": .integer(record.recipients.count),
            "envelopeGeneration": record.envelope.header.envelopeGeneration.map(ValueType.integer) ?? .null,
            "source": .string(record.source),
            "persistedAt": .string(record.persistedAt),
            "lastOpenedAt": record.lastOpenedAt.map(ValueType.string) ?? .null,
            "lastOpenRecipientUUID": record.lastOpenRecipientUUID.map(ValueType.string) ?? .null,
            "senderVerified": record.lastSenderVerified.map(ValueType.bool) ?? .null,
            "lastOpenError": record.lastOpenError.map(ValueType.string) ?? .null
        ]
    }

    private static func persistedEncryptedMessageObject(_ record: PersistedEncryptedMessageRecord) -> Object {
        [
            "messageID": .string(record.messageID),
            "senderIdentityUUID": .string(record.senderIdentityUUID),
            "senderDisplayName": .string(record.senderDisplayName),
            "contentType": .string(record.contentType),
            "topic": .string(record.topic),
            "recipientCount": .integer(record.recipients.count),
            "recipients": .list(record.recipients.map { .object(Self.recipientDescriptorObject($0)) }),
            "envelopeGeneration": record.envelope.header.envelopeGeneration.map(ValueType.integer) ?? .null,
            "header": .object(Self.encryptedEnvelopeHeaderObject(record.envelope.header)),
            "combinedCiphertextBase64": .string(record.envelope.combinedCiphertext.base64EncodedString()),
            "senderSignatureBase64": record.envelope.senderSignature.map { .string($0.base64EncodedString()) } ?? .null,
            "source": .string(record.source),
            "persistedAt": .string(record.persistedAt),
            "openStatus": .string(record.openStatus),
            "lastOpenedAt": record.lastOpenedAt.map(ValueType.string) ?? .null,
            "lastOpenRecipientUUID": record.lastOpenRecipientUUID.map(ValueType.string) ?? .null,
            "senderVerified": record.lastSenderVerified.map(ValueType.bool) ?? .null,
            "lastOpenError": record.lastOpenError.map(ValueType.string) ?? .null
        ]
    }
}
