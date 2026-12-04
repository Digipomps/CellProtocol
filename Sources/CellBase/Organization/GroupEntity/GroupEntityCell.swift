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

// The cell the owners of a group act through. It holds no key and signs
// nothing for the group: it asks the group's vault cell, as the cell owner
// both cells share, through the vault cell's own keys.
//
// Which group it serves is not in its storage and not in a process static. At
// every access the cell proves its owner key against the identity vault of
// the host of its own resolver and looks its group up in that resolver's
// table by the key's fingerprint. The host has recorded which cell is the
// group cell; any other cell that finds the entry is refused. Before every
// call to the vault, the cell compares what its resolver holds at the vault's
// name with the vault cell the host recorded, and with its own owner.
//
// Access is by Agreement only. The template has one condition, the cell's own
// answer to "is this requester an owner of the group", and that condition is
// evaluated again at every access. An owner is a member of the policy in
// force while the vault is ready, and a founder named by the definition in
// every other phase. Owners are matched on uuid, key, algorithm and curve; a
// display name is a label and matches nothing.
//
// The cell's persisted state is its own proposal log as raw bytes, the role
// catalogue the owners have decided on (when they have), and the anchor of
// the group it found itself bound to. Every write is a verified persist.
//
// An owner's decision counts when it is signed with the owner's own key, is
// submitted by that owner, and carries fresh-authentication evidence over a
// challenge that binds the proposal, the decision, the approver and a
// single-use nonce this cell issued for that one answer, at most two minutes
// before. The nonces live in memory only: a restart forgets every one.

public enum GroupEntityCellError: Error, Equatable, Sendable {
    /// The key needs another phase. The code says why the group is refused;
    /// nil when it is not refused (for example `genesis.create` on a group
    /// that already exists).
    case notReady(GroupEntityRefusal?)
    /// The group's vault is stopped. Nothing is proposed, decided or signed.
    case stopped
    case invalidPayload(String)
    /// The call was understood and is not accepted. The code is fixed.
    case refused(String)
    case persistenceUnavailable
    /// The vault was busy signing. Nothing was signed; ask again.
    case retry

    public var reasonCode: String {
        switch self {
        case .notReady(let refusal): return refusal?.rawValue ?? "wrong_phase"
        case .stopped: return "stopped"
        case .invalidPayload(let code): return code
        case .refused(let code): return code
        case .persistenceUnavailable: return "persistence_unavailable"
        case .retry: return "retry"
        }
    }
}

public final class GroupEntityCell: GeneralCell, VerifiablePersistedState {
    public typealias Phase = OrganizationVaultCell.Phase

    /// Fields of the `state` value.
    enum StateField {
        static let phase = "phase"
        static let refusal = "refusal"
        static let stopped = "stopped"
        static let keyNote = "keyNote"
        static let keyNoteCode = "keyNoteCode"
        static let keyIsExportable = "keyIsExportable"
        static let keyKind = "keyKind"
        static let sealHash = "sealHash"
        static let genesisOpen = "genesisOpen"
        static let genesis = "genesis"
        static let hasProposals = "hasProposals"
        static let proposals = "proposals"
        static let policyLabel = "policyLabel"
        static let policyLabelCode = "policyLabelCode"
        static let owners = "owners"
        static let agreement = "agreement"
        static let agreementTemplates = "agreementTemplates"
        static let selectedTemplate = "selectedTemplate"
        static let rolesCount = "rolesCount"
        static let rolesCountCode = "rolesCountCode"
        static let roles = "roles"
        static let journal = "journal"
        static let newRole = "newRole"
        static let catalogue = "catalogue"
        static let anchor = "anchor"
        static let trustTier = "trustTier"
        /// The language labels are shown in, and every label shown from
        /// another language or as a placeholder.
        static let locale = "locale"
        static let labelGaps = "labelGaps"
        /// Present, and true, only on a test host.
        static let testHost = "testHost"
        /// All a reader gets while the group is refused or its vault's store
        /// failed, on a production host. A test host adds `testHost`.
        static let refusedFields: Set<String> = [phase, refusal, keyNote, keyNoteCode]
    }

    /// Fields of `genesis.seal` and `genesis.create`.
    enum GenesisField {
        static let sealJSON = "sealJSON"
        static let sealHash = "sealHash"
        static let founders = "founders"
        static let signedBy = "signedBy"
        static let genesisOpenUntil = "genesisOpenUntil"
        static let created = "created"
    }

    /// Payload field every set may carry.
    static let purposeField = "purposeRef"

    static let softwareKeyKind = "software-test"
    static let custodyKeyKind = "custody"

    /// Fields of `proposal.create`, `proposal.challenge`, `proposal.approve`,
    /// `proposal.reject` and `log`. The fields the vault's `propose` shares
    /// have the vault's names.
    enum ProposalField {
        static let kind = OrganizationVaultCell.ActionField.kind
        static let subject = OrganizationVaultCell.ActionField.subject
        static let recipient = "recipient"
        static let role = OrganizationVaultCell.ActionField.role
        static let cohort = OrganizationVaultCell.ActionField.cohort
        static let validUntil = OrganizationVaultCell.ActionField.validUntil
        static let credentialIDs = OrganizationVaultCell.ActionField.credentialIDs
        static let templateID = "templateID"
        static let addOwner = "addOwner"
        static let removeOwnerUUID = "removeOwnerUUID"
        static let proposalID = "proposalID"
        static let proposalHash = "proposalHash"
        static let proposalJSON = "proposalJSON"
        static let summary = "summary"
        static let summaryFingerprint = "summaryFingerprint"
        static let rule = "rule"
        static let expiresAt = "expiresAt"
        static let approvalJSON = "approvalJSON"
        static let status = "status"
        static let statusReason = "statusReason"
        static let resultRef = "resultRef"
        static let events = "events"
        static let records = "records"
        static let intact = "intact"
        // proposal.challenge
        static let decision = "decision"
        static let nonce = "nonce"
        static let challenge = "challenge"
        static let approverJSON = "approverJSON"
        static let locale = "locale"
        static let shownSummary = "shownSummary"
        // catalogue.propose
        static let roles = "roles"
        static let mode = "mode"
    }

    /// Fields of `status.list`: `GroupStatusListAnswer.Field`, public for
    /// consumers that fetch the answer over their own transport.
    typealias StatusListField = GroupStatusListAnswer.Field

    /// Fields of `credentials.mine`.
    enum CredentialField {
        static let credentials = "credentials"
        static let id = "id"
        static let credentialJSON = "credentialJSON"
        static let revoked = "revoked"
        static let state = "state"
    }

    static let genesisCreatedTopic = "group.genesis.created"
    static let proposalCreatedTopic = "group.proposal.created"
    static let proposalApprovedTopic = "group.proposal.approved"
    static let proposalRejectedTopic = "group.proposal.rejected"
    static let proposalSignedTopic = "group.proposal.signed"
    static let proposalExpiredTopic = "group.proposal.expired"
    static let proposalFailedTopic = "group.proposal.failed"

    /// Proposals that wait for a decision at one time. One more is refused.
    static let maximumPendingProposals = 64

    /// The template's only condition: the cell's own answer to "is this
    /// requester an owner of the group".
    static let admissionCondition = LookupCondition(
        keypath: "target.\(GroupEntityContract.admission)",
        expectedValue: .bool(true)
    )

    /// The keys the template grants. A key without an intercept has no grant.
    static let implementedReadKeys: [String] = GroupEntityContract.readKeys
    static let implementedWriteKeys: [String] = GroupEntityContract.writeKeys
    /// The cell's flow. Granted to the owners so an open surface hears that
    /// another owner proposed or decided; see `flow(requester:)`.
    static let feedKey = "feed"

    /// Fields of the draft keys and of `state.newRole`.
    enum DraftField {
        /// What a text field sends: the text, bare or under this name.
        static let value = "value"
        /// What a picker or a list row sends: the id, bare or under this name.
        static let id = "id"
        static let recipient = "recipient"
        static let recipientResolved = "recipientResolved"
        static let roles = "roles"
        static let selectedRole = "selectedRole"
        static let cohorts = "cohorts"
        static let selectedCohort = "selectedCohort"
        static let validUntil = "validUntil"
        static let preview = "preview"
        static let previewCode = "previewCode"
        static let previewFingerprint = "previewFingerprint"
        static let rule = "rule"
        static let ruleCode = "ruleCode"
    }

    /// Owners a group has at most: as many founders as a definition takes,
    /// and a policy amendment that would add one more is refused
    /// (`too_many_owners`). Every owner then has a place under
    /// `maximumDrafts`.
    static let maximumOwners = GroupDefinition.maximumFounders
    /// Requesters with a draft at one time. A requester with no draft is
    /// refused one more (`too_many_drafts`); no draft is ever dropped to
    /// make room, so one requester cannot clear another's. Only owners keep
    /// a draft past the next access, and they are never more than this, so
    /// no owner is refused a draft for want of a place.
    static let maximumDrafts = maximumOwners
    /// Longest text a draft field holds.
    static let maximumDraftFieldLength = 256

    /// What one owner is filling in for a new role. In memory only.
    struct NewRoleDraft: Equatable {
        var recipient = ""
        /// What the host's resolver said about `recipient` when it was set.
        /// Shown to the owner; the proposal resolves again.
        var recipientResolved = ""
        /// The recipient's name as the host's resolver gave it, and their
        /// key's DID, when it found them. The preview names them by it, and
        /// says the fingerprint of the summary the vault will make.
        var recipientLabel = ""
        var recipientDID: String?
        var role: String?
        var cohort: String?
        var validUntil = ""
    }

    /// What one owner has chosen and not yet proposed. In memory only,
    /// never persisted, and never shown to another requester.
    struct Draft: Equatable {
        var selectedTemplate: String?
        var newRole = NewRoleDraft()
    }

    private enum CodingKeys: String, CodingKey {
        case logData
        case catalogueData
        case groupAnchorID
    }

    /// What the cell file holds besides GeneralCell's own fields.
    struct Stored: Equatable {
        var logData: Data?
        /// The role catalogue the owners decided on, with what proves it. nil
        /// while the group has the catalogue its definition gives.
        var catalogueData: Data?
        /// The anchor of the group the cell found itself bound to. It selects
        /// nothing: a group it does not agree with is refused.
        var groupAnchorID: String?
    }

    // MARK: Binding

    /// The cell's group and its host, as found now.
    struct Bound {
        let entry: GroupTableEntry
        let context: GroupHostContext

        var definition: GroupDefinition { entry.definition }
        var adapters: GroupHostAdapters { entry.adapters }
        var messages: GroupMessageTable { entry.definition.messages }
    }

    enum Binding {
        case bound(Bound)
        /// Why the cell has no group, and the host of its resolver when
        /// there is one.
        case unbound(GroupEntityRefusal, GroupHostContext?)

        var context: GroupHostContext? {
            switch self {
            case .bound(let bound): return bound.context
            case .unbound(_, let context): return context
            }
        }

        var bound: Bound? {
            if case .bound(let bound) = self { return bound }
            return nil
        }
    }

    /// What the vault cell answered the cell owner just now, with the
    /// binding it was asked under.
    struct VaultView {
        var phase: Phase
        var stopped = false
        var keyIsExportable: Bool?
        var sealHash: String?
        var genesisOpen = false
        var ledger: Ledger?
        var bound: Bound?
        var isTestHost = false

        static func refused(_ code: GroupEntityRefusal, _ binding: Binding) -> VaultView {
            VaultView(
                phase: .refused(code), bound: binding.bound,
                isTestHost: binding.context?.isTestHost == true)
        }
    }

    struct JournalRow {
        var sequence: Int
        var recordedAt: String
        var actionClass: String
        var proposalHash: Data
        var payloadHash: Data
        var payloadSummary: String
        var approverUUIDs: [String]
    }

    /// The vault's `ledger`, decoded.
    struct Ledger {
        var policy: GovernancePolicy
        var policyHash: Data
        var journal: [JournalRow]
        var statusSequence: Int
        var revoked: Set<String>
        var credentials: [VCClaim]
        /// The signed status list, as the vault holds it, and its bytes.
        var statusList: OrganizationRoleStatusList
        var statusListJSON: Data
        /// The vault's signed statement that the list is current, as JSON
        /// bytes, when it gave one.
        var statusFreshnessJSON: Data?
    }

    struct Runtime {
        var committed: Stored
        /// Set only while a write is on its way to storage.
        var pending: Stored?
        /// The log as the cell holds it now. It can be ahead of storage by
        /// what reconciling and sweeping found; that is stored with the next
        /// mutation.
        var log = GroupProposalLog()
        /// The catalogue the owners decided on, verified. nil while the
        /// definition's stands.
        var catalogue: GroupCatalogueState?
        /// A refusal of the cell's own: its log or catalogue does not
        /// verify, or the vault is behind its log.
        var localRefusal: GroupEntityRefusal?
        /// True once the stored bytes have been decoded.
        var decoded = false
        /// True once the log has been held against the vault.
        var started = false
        /// The anchor of the group the cell was last found bound to.
        var boundAnchorID: String?
        /// The seal with the founders' signatures so far. In memory only: a
        /// restart before the last founder has signed starts the round again.
        var pendingSeal: OrganizationGenesisSeal?
        var emit: ((FlowElement) -> Void)?
        /// Drafts by requester uuid.
        var drafts: [String: Draft] = [:]
        /// The single-use nonces an approval must answer. Never persisted.
        var nonces = GroupApprovalNonceBook()
    }

    private let lock = NSLock()
    private var runtime: Runtime
    let gate = GroupMutationGate()

    public required init(owner: Identity) async {
        runtime = Runtime(committed: Stored())
        await super.init(owner: owner)
        // GeneralCell installs the bindings before the first access.
    }

    /// Reads the bytes and decodes nothing, so a damaged log gives a refused
    /// phase and not a cell that cannot load. A field that is there and is
    /// not what it should be makes the cell unavailable: nothing is then
    /// written over it.
    public required init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        runtime = Runtime(committed: Stored(
            logData: try container.decodeIfPresent(Data.self, forKey: .logData),
            catalogueData: try container.decodeIfPresent(Data.self, forKey: .catalogueData),
            groupAnchorID: try container.decodeIfPresent(String.self, forKey: .groupAnchorID)
        ))
        try super.init(from: decoder)
    }

    public override func encode(to encoder: Encoder) throws {
        try super.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        let stored = read { $0.pending ?? $0.committed }
        try container.encodeIfPresent(stored.logData, forKey: .logData)
        try container.encodeIfPresent(stored.catalogueData, forKey: .catalogueData)
        try container.encodeIfPresent(stored.groupAnchorID, forKey: .groupAnchorID)
    }

    // MARK: Verified persist

    private struct DigestForm: Encodable {
        var uuid: String
        var ownerUUID: String
        var ownerKey: String?
        var logData: Data?
        var catalogueData: Data?
        var groupAnchorID: String?
    }

    /// Over what `encode(to:)` writes of the cell's own, with the cell's
    /// identity. The same on the live cell and on the copy read back.
    public func persistedStateDigest() throws -> Data {
        let stored = read { $0.pending ?? $0.committed }
        let owner = storedOwnerIdentity
        let form = DigestForm(
            uuid: uuid,
            ownerUUID: owner.uuid,
            ownerKey: owner.signingPublicKeyFingerprint,
            logData: stored.logData,
            catalogueData: stored.catalogueData,
            groupAnchorID: stored.groupAnchorID
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var message = Data("haven.group.entity-cell-state.v1\n".utf8)
        message.append(try encoder.encode(form))
        return Data(SHA256.hash(data: message))
    }

    // MARK: State access

    func read<T>(_ body: (Runtime) throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body(runtime)
    }

    func write<T>(_ body: (inout Runtime) throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body(&runtime)
    }

    /// The log bytes storage is known to hold.
    var persistedLogData: Data? {
        read { $0.committed.logData }
    }

    /// The catalogue bytes storage is known to hold.
    var persistedCatalogueData: Data? {
        read { $0.committed.catalogueData }
    }

    /// The anchor the cell file holds.
    var storedGroupAnchorID: String? {
        read { $0.committed.groupAnchorID }
    }

    /// The log as the cell holds it now.
    var currentLog: GroupProposalLog {
        read { $0.log }
    }

    /// How many requesters have a draft now.
    var draftCount: Int {
        read { $0.drafts.count }
    }

    /// How many approval nonces are outstanding now.
    var outstandingNonceCount: Int {
        read { $0.nonces.outstandingCount }
    }

    func draft(of requester: Identity) -> Draft {
        read { $0.drafts[requester.uuid] ?? Draft() }
    }

    /// Changes the requester's own draft. An empty draft is not kept. A
    /// requester who has no draft while `maximumDrafts` requesters have one
    /// is refused (`too_many_drafts`) and nothing changes; clearing a draft
    /// is never refused.
    func updateDraft(of requester: Identity, _ change: (inout Draft) -> Void) throws {
        let key = requester.uuid
        try write { runtime in
            var draft = runtime.drafts[key] ?? Draft()
            change(&draft)
            guard draft != Draft() else {
                runtime.drafts[key] = nil
                return
            }
            guard runtime.drafts[key] != nil || runtime.drafts.count < Self.maximumDrafts else {
                throw GroupEntityCellError.refused("too_many_drafts")
            }
            runtime.drafts[key] = draft
        }
    }

    func withGate<T>(_ body: () async throws -> T) async throws -> T {
        await gate.acquire()
        do {
            let result = try await body()
            await gate.release()
            return result
        } catch {
            await gate.release()
            throw error
        }
    }

    /// Finds the cell's group. Run at every access, never once: an entry
    /// that arrives later is found, and one that no longer fits refuses.
    /// Nothing the cell has stored takes part in the lookup.
    func binding() async -> Binding {
        guard let resolver = owningResolver,
              let context = resolver.groupTable.hostContext else {
            return .unbound(.notRegistered, nil)
        }
        guard let fingerprint = storedOwnerIdentity.signingPublicKeyFingerprint,
              (try? await requireSigningOwner(in: context.identityVault)) != nil else {
            return .unbound(.cellOwnerUnavailable, context)
        }
        guard let entry = resolver.groupTable.entry(forOwnerKeyFingerprint: fingerprint) else {
            return .unbound(.notRegistered, context)
        }
        guard let owner = try? IdentityLinkProtocolService.descriptor(for: storedOwnerIdentity),
              GroupKeyMaterial.same(owner, entry.definition.cellOwnerKey) else {
            return .unbound(.cellOwnerNotExpected, context)
        }
        // The group's two cells share the owner key. Only the one the host
        // recorded as the group cell is the group cell.
        guard let recorded = entry.state.groupCellUUID else {
            return .unbound(.notRegistered, context)
        }
        guard recorded == uuid else {
            return .unbound(.groupBindingMismatch, context)
        }
        let anchorID = entry.anchor.id
        let agrees = write { runtime -> Bool in
            if let held = runtime.committed.groupAnchorID, held != anchorID { return false }
            if let held = runtime.boundAnchorID, held != anchorID { return false }
            runtime.boundAnchorID = anchorID
            return true
        }
        guard agrees else {
            return .unbound(.groupBindingMismatch, context)
        }
        return .bound(Bound(entry: entry, context: context))
    }

    // MARK: Start

    /// Registers the keys and the template. Nothing is read from the vault
    /// and nothing is persisted here: the group may not be bound yet.
    public override func installCellRuntimeBindingsForAccess() async throws {
        let owner = storedOwnerIdentity
        agreementAdmissionPolicy = .automaticWhenConditionsMet
        agreementTemplate.conditions = [Self.admissionCondition]
        var grants: [Grant] = []
        for key in Self.implementedReadKeys {
            grants.append(Grant("Read \(key) of the group", keypath: key, permission: "r---"))
        }
        for key in Self.implementedWriteKeys {
            grants.append(Grant("Act on the group through \(key)", keypath: key, permission: "-w--"))
        }
        grants.append(Grant("Hear what happens in the group", keypath: Self.feedKey, permission: "r---"))
        agreementTemplate.grants = grants
        // An identity linked to the cell owner must not pass as the owner.
        await IdentityLinkRegistry.shared.markOrganization(ownerUUID: owner.uuid, machineIdentityUUIDs: [])
        decodeStored()
        await setupKeys(owner: owner)
        let emit = await makeCellOwnedFlowEmitterForRuntimeBinding(requester: owner)
        write { $0.emit = emit }
    }

    /// The stored bytes are decoded once. Bytes that are not a log, or a log
    /// whose chain does not verify, refuse the cell; so do catalogue bytes
    /// that do not decode. A catalogue is verified against the vault later.
    private func decodeStored() {
        let (log, catalogue, done) = read { ($0.committed.logData, $0.committed.catalogueData, $0.decoded) }
        guard done == false else { return }
        var refusal: GroupEntityRefusal?
        var decodedLog = GroupProposalLog()
        if let log {
            if let found = try? JSONDecoder().decode(GroupProposalLog.self, from: log), found.isIntact() {
                decodedLog = found
            } else {
                refusal = .logUndecodable
            }
        }
        var decodedCatalogue: GroupCatalogueState?
        if refusal == nil, let catalogue {
            if let found = try? JSONDecoder().decode(GroupCatalogueState.self, from: catalogue) {
                decodedCatalogue = found
            } else {
                refusal = .catalogueInvalid
            }
        }
        write {
            $0.log = decodedLog
            $0.catalogue = decodedCatalogue
            if let refusal, $0.localRefusal == nil {
                $0.localRefusal = refusal
            }
            $0.decoded = true
        }
        if let refusal {
            CellBase.diagnosticLog(
                "GroupEntityCell \(uuid) refused to start: \(refusal.rawValue)",
                domain: .lifecycle
            )
        }
    }

    // MARK: The vault

    /// The vault cell and the identity this cell calls it as: the owner both
    /// cells share. Resolved at each use, never kept. What answers at the
    /// vault's name must be the cell the host recorded as this group's vault,
    /// owned by this cell's own owner; otherwise nothing is called.
    func vault(_ bound: Bound) async throws -> (cell: Meddle, owner: Identity) {
        guard let owner = try? await requireSigningOwner(in: bound.context.identityVault) else {
            throw GroupEntityCellError.notReady(.cellOwnerUnavailable)
        }
        guard let resolver = owningResolver else {
            throw GroupEntityCellError.notReady(.vaultUnreachable)
        }
        guard let recorded = bound.entry.state.vaultCellUUID else {
            throw GroupEntityCellError.notReady(.vaultBindingMismatch)
        }
        guard let found = await resolver.liveNamedCell(named: bound.definition.names.vault) else {
            throw GroupEntityCellError.notReady(.vaultUnreachable)
        }
        guard found.uuid == recorded, found.uuid != uuid else {
            throw GroupEntityCellError.notReady(.vaultBindingMismatch)
        }
        guard let foundOwner = try? await found.getOwner(requester: owner),
              foundOwner.uuid == owner.uuid,
              let fingerprint = owner.signingPublicKeyFingerprint,
              foundOwner.signingPublicKeyFingerprint == fingerprint else {
            throw GroupEntityCellError.notReady(.vaultBindingMismatch)
        }
        guard let cell = found as? Meddle else {
            throw GroupEntityCellError.notReady(.vaultUnreachable)
        }
        return (cell, owner)
    }

    /// Reads the vault's `state`, and its `ledger` when it is ready. Anything
    /// that goes wrong on the way is one fixed refusal.
    func vaultView(_ binding: Binding) async -> VaultView {
        guard case .bound(let bound) = binding else {
            if case .unbound(let code, _) = binding {
                return .refused(code, binding)
            }
            return .refused(.notRegistered, binding)
        }
        // A refusal the host holds against the group refuses both cells,
        // whatever the other one holds.
        if let refusal = bound.entry.state.refusal {
            return .refused(refusal, binding)
        }
        do {
            let (vault, owner) = try await vault(bound)
            guard case .object(var state) = try await vault.get(
                keypath: OrganizationVaultCellContract.state,
                requester: owner
            ), case .string(var phaseName)? = state[OrganizationVaultCell.StateField.phase] else {
                return .refused(.vaultUnreachable, binding)
            }
            // A vault whose store failed starts again from what storage
            // holds when it is asked for its ledger; its `state` does not.
            if phaseName == Phase.storeFailed.name {
                if case .object? = try? await vault.get(
                    keypath: OrganizationVaultCellContract.ledger,
                    requester: owner
                ) {
                    // The write that failed may have reached storage all the
                    // same. The log is held against the journal again.
                    write { $0.started = false }
                }
                guard case .object(let again) = try await vault.get(
                    keypath: OrganizationVaultCellContract.state,
                    requester: owner
                ), case .string(let nameAgain)? = again[OrganizationVaultCell.StateField.phase] else {
                    return .refused(.vaultUnreachable, binding)
                }
                state = again
                phaseName = nameAgain
            }
            var view: VaultView
            switch phaseName {
            case Phase.ready.name:
                view = VaultView(phase: .ready)
            case Phase.awaitingGenesis.name:
                view = VaultView(phase: .awaitingGenesis)
            case Phase.storeFailed.name:
                view = VaultView(phase: .storeFailed)
            default:
                guard phaseName == Phase.refused(.restoreFailed).name,
                      case .string(let raw)? = state[OrganizationVaultCell.StateField.refusal],
                      let code = GroupEntityRefusal(rawValue: raw) else {
                    return .refused(.vaultUnreachable, binding)
                }
                view = .refused(code, binding)
            }
            view.bound = bound
            view.isTestHost = bound.context.isTestHost
            if case .bool(let stopped)? = state[OrganizationVaultCell.StateField.stopped] {
                view.stopped = stopped
            }
            // A stop the host holds stops this cell too, whatever the vault
            // answered.
            if bound.entry.state.stop != nil || bound.entry.state.configuredStop != nil {
                view.stopped = true
            }
            if case .bool(let exportable)? = state[OrganizationVaultCell.StateField.keyIsExportable] {
                view.keyIsExportable = exportable
            }
            if case .string(let sealHash)? = state[OrganizationVaultCell.StateField.sealHash] {
                view.sealHash = sealHash
            }
            if case .bool(let open)? = state[OrganizationVaultCell.StateField.genesisOpen] {
                view.genesisOpen = open
            }
            if view.phase == .ready {
                guard case .object(let ledger) = try await vault.get(
                    keypath: OrganizationVaultCellContract.ledger,
                    requester: owner
                ), let decoded = Self.ledger(from: ledger) else {
                    var unreachable = VaultView.refused(.vaultUnreachable, binding)
                    unreachable.stopped = view.stopped
                    unreachable.keyIsExportable = view.keyIsExportable
                    return unreachable
                }
                view.ledger = decoded
            }
            return view
        } catch GroupEntityCellError.notReady(let code?) {
            return .refused(code, binding)
        } catch {
            return .refused(.vaultUnreachable, binding)
        }
    }

    private static func ledger(from object: Object) -> Ledger? {
        typealias Field = OrganizationVaultCell.LedgerField
        guard case .data(let policyJSON)? = object[Field.policyJSON],
              let policy = try? JSONDecoder().decode(GovernancePolicy.self, from: policyJSON),
              let policyHash = try? policy.policyHash(),
              case .integer(let statusSequence)? = object[Field.statusSequence],
              case .list(let revokedValues)? = object[Field.revokedCredentialIDs],
              case .list(let journalValues)? = object[Field.journal],
              case .list(let credentialValues)? = object[Field.credentials],
              case .data(let statusListJSON)? = object[Field.statusListJSON],
              let statusList = try? JSONDecoder().decode(OrganizationRoleStatusList.self, from: statusListJSON),
              statusList.sequence == statusSequence else {
            return nil
        }
        var revoked = Set<String>()
        for value in revokedValues {
            guard case .string(let id) = value else { return nil }
            revoked.insert(id)
        }
        // The list and the ids beside it are one snapshot of the vault.
        guard Set(statusList.revokedCredentialIDs) == revoked else { return nil }
        var journal: [JournalRow] = []
        for value in journalValues {
            guard case .object(let entry) = value,
                  case .integer(let sequence)? = entry["sequence"],
                  case .string(let recordedAt)? = entry["recordedAt"],
                  case .string(let actionClass)? = entry["actionClass"],
                  case .string(let proposalHashText)? = entry["proposalHash"],
                  let proposalHash = Data(base64Encoded: proposalHashText),
                  case .string(let payloadHashText)? = entry["payloadHash"],
                  let payloadHash = Data(base64Encoded: payloadHashText),
                  case .string(let payloadSummary)? = entry["payloadSummary"],
                  case .list(let approverValues)? = entry["approverUUIDs"] else {
                return nil
            }
            var approverUUIDs: [String] = []
            for approver in approverValues {
                guard case .string(let uuid) = approver else { return nil }
                approverUUIDs.append(uuid)
            }
            journal.append(JournalRow(
                sequence: sequence,
                recordedAt: recordedAt,
                actionClass: actionClass,
                proposalHash: proposalHash,
                payloadHash: payloadHash,
                payloadSummary: payloadSummary,
                approverUUIDs: approverUUIDs
            ))
        }
        var credentials: [VCClaim] = []
        for value in credentialValues {
            guard case .object(let row) = value,
                  case .data(let credentialJSON)? = row[Field.credentialJSON],
                  let credential = try? JSONDecoder().decode(VCClaim.self, from: credentialJSON) else {
                return nil
            }
            credentials.append(credential)
        }
        return Ledger(
            policy: policy,
            policyHash: policyHash,
            journal: journal,
            statusSequence: statusSequence,
            revoked: revoked,
            credentials: credentials,
            statusList: statusList,
            statusListJSON: statusListJSON,
            statusFreshnessJSON: {
                if case .data(let bytes)? = object[Field.statusFreshnessJSON] { return bytes }
                return nil
            }()
        )
    }

    /// The group's phase: the vault's, unless this cell has a refusal of its
    /// own. A refusal of the vault's is shown first.
    func phase(_ view: VaultView) -> Phase {
        if case .refused = view.phase {
            return view.phase
        }
        if let local = read({ $0.localRefusal }) {
            return .refused(local)
        }
        return view.phase
    }

    /// Holds the log against the vault, once, the first time the vault
    /// answers with a phase the log can be held against. In memory only.
    /// Call inside the gate.
    func startInsideGate(_ view: VaultView) {
        guard read({ $0.started }) == false, let bound = view.bound else { return }
        // A log whose genesis names another seal, or that holds another
        // group's proposals, is another group's log, whatever cell file it
        // was found in: storage swapped under this group's UUID.
        if read({ $0.localRefusal }) == nil,
           Self.logBelongs(read { $0.log }, to: bound.definition) == false {
            write {
                if $0.localRefusal == nil {
                    $0.localRefusal = .sealNotExpected
                }
            }
        }
        switch view.phase {
        case .awaitingGenesis:
            // A log that says the group exists, beside a vault that says it
            // never did: the vault's storage is gone or was put back.
            let (log, catalogue) = read { ($0.log, $0.catalogue) }
            let groupExisted = log.events.contains { $0.kind == GroupProposalEventKind.genesis }
                || log.records.contains { $0.status == .signed }
                || catalogue != nil
            write {
                if groupExisted, $0.localRefusal == nil {
                    $0.localRefusal = .vaultBehindGroupLog
                }
                $0.started = true
            }
        case .ready:
            guard let ledger = view.ledger else { return }
            reconcile(with: ledger, bound)
            let (log, stored) = read { ($0.log, $0.catalogue) }
            let catalogueHolds = Self.catalogueMatchesLog(stored, log: log, anchorID: bound.definition.anchor.id)
                && stored.map { Self.verify($0, ledger: ledger, definition: bound.definition) } ?? true
            if catalogueHolds == false {
                write {
                    if $0.localRefusal == nil {
                        $0.localRefusal = .catalogueInvalid
                    }
                }
            }
            write { $0.started = true }
        case .refused, .storeFailed:
            // Nothing to hold the log against yet.
            break
        }
        if let refusal = read({ $0.localRefusal }), refusal != .logUndecodable {
            CellBase.diagnosticLog(
                "GroupEntityCell \(uuid) refused: \(refusal.rawValue)",
                domain: .lifecycle
            )
        }
    }

    /// Whether `log` can be the log of the group `definition` describes:
    /// every genesis event names the seal the definition derives, and every
    /// record is a proposal for this group or for its catalogue. A
    /// definition with no seal to expect has an empty log.
    static func logBelongs(_ log: GroupProposalLog, to definition: GroupDefinition) -> Bool {
        let anchorID = definition.anchor.id
        guard let expected = try? definition.expectedSealHash().base64EncodedString() else {
            return log.events.isEmpty && log.records.isEmpty
        }
        for event in log.events where event.kind == GroupProposalEventKind.genesis {
            guard event.detail == expected else { return false }
        }
        return log.records.allSatisfy {
            $0.proposal.organizationAnchorID == anchorID || isCatalogue($0.proposal, anchorID: anchorID)
        }
    }

    /// Holds every record against the vault's journal. A record that waits
    /// while the journal holds its proposal was signed before a crash: it is
    /// signed. A record that says signed while the journal does not hold it
    /// means the vault's storage is older than the log: the group is refused.
    /// A catalogue record is the cell's own and is not in the journal.
    private func reconcile(with ledger: Ledger, _ bound: Bound) {
        let journal = Set(ledger.journal.map(\.proposalHash))
        let anchorID = bound.definition.anchor.id
        var next = read { $0.log }
        var behind = false
        var changed = false
        for index in next.records.indices {
            guard Self.isCatalogue(next.records[index].proposal, anchorID: anchorID) == false,
                  let hash = try? next.records[index].proposal.proposalHash() else { continue }
            switch next.records[index].status {
            case .pending where journal.contains(hash):
                next.records[index].status = .signed
                next.records[index].statusReason = "reconciled"
                try? next.append(
                    GroupProposalEventKind.signed,
                    proposalID: next.records[index].proposal.proposalID,
                    actorUUID: uuid,
                    detail: "reconciled",
                    now: bound.context.now
                )
                changed = true
            case .signed where journal.contains(hash) == false:
                behind = true
            default:
                break
            }
        }
        write {
            if changed {
                $0.log = next
            }
            if behind, $0.localRefusal == nil {
                $0.localRefusal = .vaultBehindGroupLog
            }
        }
    }

    /// A proposal that waits is over when its time is up, when the policy it
    /// was made under is no longer in force, for a revocation when the status
    /// list has moved past the one it would have signed, and for a catalogue
    /// change when another change was applied first. In memory; stored with
    /// the next mutation. Drafts of anyone who is no owner now are dropped.
    /// Call inside the gate.
    func sweep(_ view: VaultView) {
        guard phase(view) == .ready, let ledger = view.ledger, let bound = view.bound else { return }
        // A draft is its owner's. One held for anyone who is no owner of the
        // policy in force now is of no use to them, and would take a place
        // under `maximumDrafts` an owner needs.
        let owners = Set(ledger.policy.owners.map(\.uuid))
        write { $0.drafts = $0.drafts.filter { owners.contains($0.key) } }
        let now = bound.context.now
        let anchorID = bound.definition.anchor.id
        let catalogueVersion = read { $0.catalogue?.version ?? 0 }
        var next = read { $0.log }
        var expired: [String] = []
        for index in next.records.indices where next.records[index].status == .pending {
            let record = next.records[index]
            let reason: String
            if let expiresAt = GroupDefinition.date(record.proposal.expiresAt), now <= expiresAt {
                if record.proposal.policyHash != ledger.policyHash {
                    reason = "policy_changed"
                } else if Self.isCatalogue(record.proposal, anchorID: anchorID) {
                    guard let payload = try? JSONDecoder().decode(GroupCataloguePayload.self, from: record.payloadJSON),
                          payload.version != catalogueVersion + 1 else {
                        continue
                    }
                    reason = "catalogue_changed"
                } else if record.proposal.actionClass == OrganizationActionClass.roleRevoke
                            || record.proposal.actionClass == OrganizationActionClass.membershipRevoke,
                          (try? JSONDecoder().decode(OrganizationRoleStatusList.self, from: record.payloadJSON))?
                              .sequence != ledger.statusSequence + 1 {
                    reason = "status_list_moved"
                } else {
                    continue
                }
            } else {
                reason = "expired"
            }
            next.records[index].status = .expired
            next.records[index].statusReason = reason
            try? next.append(
                GroupProposalEventKind.expired,
                proposalID: record.proposal.proposalID,
                actorUUID: uuid,
                detail: reason,
                now: now
            )
            expired.append(record.proposal.proposalID)
        }
        guard expired.isEmpty == false else { return }
        write { $0.log = next }
        for proposalID in expired {
            emit(Self.proposalExpiredTopic, [ProposalField.proposalID: .string(proposalID)])
        }
    }

    /// The vault's view with the log held against it. Not for callers inside
    /// the gate.
    func startedView() async -> VaultView {
        await started(after: await vaultView(await binding()))
    }

    /// Starts the cell when it has not started, and answers the view it
    /// started on. `view` was read outside the gate: a call that held the
    /// gate meanwhile can have signed what its ledger does not hold, and a
    /// log held against it would say the vault is behind. So the vault is
    /// read again inside the gate, and the log is held against that.
    func started(after view: VaultView) async -> VaultView {
        guard read({ $0.started }) == false else { return view }
        await gate.acquire()
        let fresh = await vaultView(await binding())
        startInsideGate(fresh)
        await gate.release()
        return fresh
    }

    // MARK: Persistence

    /// The bytes that cross the cell boundary and go to storage.
    static func jsonData<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    /// Stores the log, and the catalogue when one is given, with a verified
    /// persist through the cell's own resolver. Anything but a confirmed
    /// write is `persistenceUnavailable`, and what the cell holds stays what
    /// it was. Call inside the gate.
    func persistLog(_ next: GroupProposalLog, catalogue: GroupCatalogueState? = nil) async throws {
        guard let logData = try? Self.jsonData(next) else {
            throw GroupEntityCellError.persistenceUnavailable
        }
        var catalogueData = read { $0.committed.catalogueData }
        if let catalogue {
            guard let data = try? Self.jsonData(catalogue) else {
                throw GroupEntityCellError.persistenceUnavailable
            }
            catalogueData = data
        }
        let anchorID = read { $0.committed.groupAnchorID ?? $0.boundAnchorID }
        let stored = Stored(logData: logData, catalogueData: catalogueData, groupAnchorID: anchorID)
        write { $0.pending = stored }
        guard let resolver = owningResolver else {
            write { $0.pending = nil }
            throw GroupEntityCellError.persistenceUnavailable
        }
        do {
            try await resolver.persistCellSnapshotVerified(self)
        } catch {
            write { $0.pending = nil }
            throw GroupEntityCellError.persistenceUnavailable
        }
        write {
            $0.committed = stored
            $0.pending = nil
            $0.log = next
            if let catalogue {
                $0.catalogue = catalogue
            }
        }
    }

    // MARK: Access

    /// Open before an Agreement exists: the probe the template's condition
    /// reads, the requester's own descriptor, and the requester's own
    /// credentials. Each proves key control before it answers.
    public override func validateCellSpecificAccess(
        _ requestedAccess: String,
        at keypath: String,
        for identity: Identity
    ) async -> Bool {
        requestedAccess == "r---" && GroupEntityContract.openKeys.contains(keypath)
    }

    /// The requester's public descriptor, read from its identity.
    static func presented(_ requester: Identity) -> IdentityPublicKeyDescriptor? {
        try? IdentityLinkProtocolService.descriptor(for: requester)
    }

    /// True when the requester proves control of its key and is an owner of
    /// the group: a member of the policy in force while the group is ready,
    /// a founder named by the definition in every other phase.
    func isAdmitted(_ requester: Identity) async -> Bool {
        guard let presented = Self.presented(requester),
              await verifyRequesterIdentityControl(requester) else {
            return false
        }
        let view = await startedView()
        return isOwner(presented, view: view)
    }

    /// The stored descriptor of the owner whose key `presented` has: a
    /// member of the policy in force while the group is ready, a founder in
    /// every other phase. Matched on uuid, key, algorithm and curve.
    func ownerDescriptor(_ presented: IdentityPublicKeyDescriptor, view: VaultView) -> IdentityPublicKeyDescriptor? {
        guard let bound = view.bound else { return nil }
        if case .refused = phase(view) {
            // A refused group has no owners to admit: only its founders may
            // read why it is refused.
            return bound.definition.founders.first { GroupKeyMaterial.same($0, presented) }
        }
        if phase(view) == .ready {
            guard let ledger = view.ledger else { return nil }
            return ledger.policy.owners.first { GroupKeyMaterial.same($0, presented) }
        }
        return bound.definition.founders.first { GroupKeyMaterial.same($0, presented) }
    }

    func isOwner(_ presented: IdentityPublicKeyDescriptor, view: VaultView) -> Bool {
        ownerDescriptor(presented, view: view) != nil
    }

    /// The membership half of `isAdmitted`, against a view read inside the
    /// gate. A call can wait at the gate while an amendment that removes the
    /// requester is signed, and must not go on after it.
    func isOwner(_ requester: Identity, view: VaultView) -> Bool {
        guard let presented = Self.presented(requester) else { return false }
        return isOwner(presented, view: view)
    }

    /// The flow, for an owner of the group acting through a signed contract,
    /// like every other granted key: the cell owner's own proof does not
    /// open it.
    public override func flow(requester: Identity) async throws -> AnyPublisher<FlowElement, Error> {
        guard await admittedDecision("r---", at: Self.feedKey, for: requester).allowed else {
            throw StreamState.denied
        }
        return try await super.flow(requester: requester)
    }

    /// True only for an owner of the group acting through a signed contract.
    /// The cell owner's own proof does not pass: the group cell identity is
    /// not an owner of the group.
    func admittedDecision(
        _ access: String,
        at key: String,
        for requester: Identity
    ) async -> (allowed: Bool, decision: CellAuthorizationDecision) {
        let decision = await authorizationDecision(requestedAccess: access, at: key, for: requester)
        guard decision.allowed, decision.path == .signedContract else {
            return (false, decision)
        }
        return (await isAdmitted(requester), decision)
    }

    func agreementRequired(_ decision: CellAuthorizationDecision) -> CellAuthorizationError {
        .denied(CellAuthorizationDecision(
            allowed: false,
            path: .deniedNoGrant,
            reason: "An owner's Agreement with the group is required",
            request: decision.request,
            reasonCode: "agreement_required"
        ))
    }

    private func setupKeys(owner: Identity) async {
        await registerExploreContract(
            requester: owner,
            key: GroupEntityContract.admission,
            method: .get,
            returns: ExploreContract.schema(type: "bool"),
            permissions: ["r---"],
            description: .string("True when the requester is an owner of the group and proves control of that key.")
        )
        await addInterceptForGet(requester: owner, key: GroupEntityContract.admission) { [weak self] _, requester in
            guard let self else { return .bool(false) }
            return .bool(await self.isAdmitted(requester))
        }

        await registerExploreContract(
            requester: owner,
            key: GroupEntityContract.describeIdentity,
            method: .get,
            returns: Self.descriptorSchema,
            permissions: ["r---"],
            description: .string("The requester's own public descriptor, after proof of key control. Nothing else.")
        )
        await addInterceptForGet(requester: owner, key: GroupEntityContract.describeIdentity) { [weak self] _, requester in
            guard let self else { return .string("failure") }
            guard let presented = Self.presented(requester),
                  await self.verifyRequesterIdentityControl(requester) else {
                return .string("denied")
            }
            return Self.descriptorValue(presented)
        }

        await registerExploreContract(
            requester: owner,
            key: GroupEntityContract.credentialsMine,
            method: .get,
            returns: Self.credentialsMineSchema,
            permissions: ["r---"],
            description: .string("The credentials the group has issued to the requester's own key, after proof of key control.")
        )
        await addInterceptForGet(requester: owner, key: GroupEntityContract.credentialsMine) { [weak self] _, requester in
            guard let self else { return .string("failure") }
            guard let presented = Self.presented(requester),
                  await self.verifyRequesterIdentityControl(requester) else {
                return .string("denied")
            }
            return try await self.credentialsMine(presented)
        }

        await registerExploreContract(
            requester: owner,
            key: GroupEntityContract.statusList,
            method: .get,
            returns: Self.statusListSchema,
            permissions: ["r---"],
            description: .string("The group's signed status list: issuer DID, anchor, sequence and revoked credential ids. Proof of key control required.")
        )
        await addInterceptForGet(requester: owner, key: GroupEntityContract.statusList) { [weak self] _, requester in
            guard let self else { return .string("failure") }
            guard let presented = Self.presented(requester),
                  await self.verifyRequesterIdentityControl(requester) else {
                return .string("denied")
            }
            return try await self.statusListValue(presented)
        }

        await registerRead(
            owner: owner,
            key: GroupEntityContract.state,
            returns: Self.stateSchema,
            description: "The group as its owners see it. Owner Agreement required."
        ) { cell, requester, view in
            cell.stateValue(for: requester, view: view)
        }

        await registerRead(
            owner: owner,
            key: GroupEntityContract.genesisSeal,
            returns: Self.genesisSchema,
            description: "The seal the definition derives, and who has signed it. Before the group exists only."
        ) { cell, _, view in
            let phase = cell.phase(view)
            guard phase == .awaitingGenesis, let bound = view.bound, let value = cell.genesisValue(bound) else {
                throw Self.notReady(phase)
            }
            return value
        }

        await registerMutation(
            owner: owner,
            key: GroupEntityContract.genesisCreate,
            input: ExploreContract.objectSchema(
                properties: [GenesisField.sealHash: ExploreContract.schema(
                    type: "string",
                    description: "Base64 hash of the seal the founder read from genesis.seal."
                )],
                requiredKeys: [GenesisField.sealHash]
            ),
            returns: ExploreContract.objectSchema(
                properties: [
                    GenesisField.created: ExploreContract.schema(type: "bool"),
                    GenesisField.signedBy: ExploreContract.schema(type: "list"),
                ],
                requiredKeys: [GenesisField.created, GenesisField.signedBy]
            ),
            description: "Signs the seal as the requesting founder. The group is created when every founder has signed."
        ) { cell, payload, requester, view in
            try await cell.createGenesis(payload, requester: requester, view: view)
        }

        await registerRead(
            owner: owner,
            key: GroupEntityContract.log,
            returns: Self.logSchema,
            description: "The group's own log: every proposal, decision, rejection and expiry. Owner Agreement required."
        ) { cell, _, view in
            let phase = cell.phase(view)
            guard phase == .ready else {
                throw Self.notReady(phase)
            }
            return cell.logValue()
        }

        await setupProposalKeys(owner: owner)
        await setupWrapperKeys(owner: owner)
    }

    /// A read under the owners' contract. The body runs inside the gate with
    /// the vault's view of that moment.
    func registerRead(
        owner: Identity,
        key: String,
        returns: ValueType,
        description: String,
        _ body: @escaping @Sendable (GroupEntityCell, Identity, VaultView) async throws -> ValueType
    ) async {
        await registerExploreContract(
            requester: owner,
            key: key,
            method: .get,
            returns: returns,
            permissions: ["r---"],
            description: .string(description)
        )
        await addInterceptForGet(requester: owner, key: key) { [weak self] _, requester in
            guard let self else { return .string("failure") }
            guard await self.admittedDecision("r---", at: key, for: requester).allowed else {
                return .string("denied")
            }
            return try await self.withGate {
                let view = await self.vaultView(await self.binding())
                self.startInsideGate(view)
                // The policy can have changed while this call waited.
                guard self.isOwner(requester, view: view) else {
                    return .string("denied")
                }
                self.sweep(view)
                return try await body(self, requester, view)
            }
        }
    }

    /// A set under the owners' contract. Refused to everyone else, refused
    /// for an unknown purpose, and refused while the vault is stopped. The
    /// body runs inside the gate.
    func registerMutation(
        owner: Identity,
        key: String,
        input: ValueType,
        returns: ValueType,
        description: String,
        bareValueField: String? = nil,
        _ body: @escaping @Sendable (GroupEntityCell, Object, Identity, VaultView) async throws -> ValueType
    ) async {
        await registerExploreContract(
            requester: owner,
            key: key,
            method: .set,
            input: input,
            returns: returns,
            permissions: ["-w--"],
            description: .string(description)
        )
        await addInterceptForSet(requester: owner, key: key) { [weak self] _, payload, requester in
            guard let self else { return .null }
            let verdict = await self.admittedDecision("-w--", at: key, for: requester)
            guard verdict.allowed else {
                throw self.agreementRequired(verdict.decision)
            }
            let object: Object
            switch payload {
            case .object(let value): object = value
            case .null: object = [:]
            case .string(let text):
                // A text field or a picker sends its value bare.
                guard let bareValueField else {
                    throw GroupEntityCellError.invalidPayload("payload_not_an_object")
                }
                object = [bareValueField: .string(text)]
            default: throw GroupEntityCellError.invalidPayload("payload_not_an_object")
            }
            return try await self.withGate {
                let view = await self.vaultView(await self.binding())
                try Self.requireKnownPurpose(object, view: view)
                self.startInsideGate(view)
                // The policy can have changed while this call waited.
                guard self.isOwner(requester, view: view) else {
                    throw self.agreementRequired(verdict.decision)
                }
                guard view.stopped == false else {
                    throw GroupEntityCellError.stopped
                }
                self.sweep(view)
                await self.settle(view)
                return try await body(self, object, requester, view)
            }
        }
    }

    /// A payload may say what it is for. A purpose the group does not have
    /// is refused, and so is any purpose while the cell has no group.
    private static func requireKnownPurpose(_ payload: Object, view: VaultView) throws {
        guard let stated = payload[purposeField] else { return }
        guard case .string(let purpose) = stated,
              let prefix = view.bound?.definition.purposePrefix,
              GroupEntityContract.acceptedPurposes(prefix: prefix).contains(purpose) else {
            throw GroupEntityCellError.refused("purpose_unknown")
        }
    }

    static func notReady(_ phase: Phase) -> GroupEntityCellError {
        if case .refused(let code) = phase {
            return .notReady(code)
        }
        return .notReady(nil)
    }

    /// What the vault cell threw, as this cell's own error.
    static func mapped(_ error: Error) -> GroupEntityCellError {
        if let error = error as? GroupEntityCellError {
            return error
        }
        if let error = error as? OrganizationVaultCellError {
            switch error {
            case .notReady(let code): return .notReady(code)
            case .stopped, .stopNotRecorded: return .stopped
            case .invalidPayload(let code): return .refused(code)
            case .persistenceUnavailable: return .persistenceUnavailable
            case .retry: return .retry
            }
        }
        if error is CellAuthorizationError {
            return .notReady(.vaultUnreachable)
        }
        if let error = error as? OrganizationVaultError {
            switch error {
            case .unknownCredential: return .refused("credential_unknown")
            case .amendment: return .refused("amendment_invalid")
            case .signingInProgress: return .retry
            case .stateNotStored: return .persistenceUnavailable
            default: return .refused("vault_refused")
            }
        }
        return .refused("vault_refused")
    }

    /// Sends on the cell's own feed. Ids only.
    func emit(_ topic: String, _ content: Object) {
        var element = FlowElement(
            title: topic,
            content: .object(content),
            properties: FlowElement.Properties(type: .event, contentType: .object)
        )
        element.topic = topic
        read { $0.emit }?(element)
    }

    // MARK: identity.describe

    private static var descriptorSchema: ValueType {
        ExploreContract.objectSchema(properties: GroupEntitySchema.object {
            $0["uuid"] = ExploreContract.schema(type: "string")
            $0["displayName"] = ExploreContract.schema(type: "string")
            $0["publicKey"] = ExploreContract.schema(type: "string", description: "Base64.")
            $0["algorithm"] = ExploreContract.schema(type: "string")
            $0["curveType"] = ExploreContract.schema(type: "string")
        }, requiredKeys: ["uuid", "publicKey", "algorithm", "curveType"])
    }

    /// A public descriptor in the form the definition file takes.
    static func descriptorValue(_ descriptor: IdentityPublicKeyDescriptor) -> ValueType {
        .object(GroupEntitySchema.object {
            $0["uuid"] = .string(descriptor.uuid)
            if let displayName = descriptor.displayName {
                $0["displayName"] = .string(displayName)
            }
            $0["publicKey"] = .string(descriptor.publicKey.base64EncodedString())
            $0["algorithm"] = .string(descriptor.algorithm.rawValue)
            $0["curveType"] = .string(descriptor.curveType.rawValue)
        })
    }

    // MARK: genesis

    private static var genesisSchema: ValueType {
        ExploreContract.objectSchema(properties: GroupEntitySchema.object {
            $0[GenesisField.sealJSON] = ExploreContract.schema(type: "data", description: "The seal with the signatures so far, as JSON bytes.")
            $0[GenesisField.sealHash] = ExploreContract.schema(type: "string", description: "Base64. What genesis.create must be given.")
            $0[GenesisField.founders] = ExploreContract.schema(type: "list")
            $0[GenesisField.signedBy] = ExploreContract.schema(type: "list", description: "Uuids of the founders who have signed.")
            $0[GenesisField.genesisOpenUntil] = GroupEntitySchema.nullable("string", description: "ISO 8601, or null.")
        }, requiredKeys: [GenesisField.sealJSON, GenesisField.sealHash, GenesisField.founders, GenesisField.signedBy])
    }

    /// The seal the definition derives, with the signatures collected so
    /// far. Nil when the definition names no founders.
    func genesisValue(_ bound: Bound) -> ValueType? {
        let definition = bound.definition
        guard let unsigned = try? definition.unsignedSeal(),
              let expected = try? unsigned.sealHash() else {
            return nil
        }
        let seal = read { $0.pendingSeal } ?? unsigned
        guard let sealJSON = try? Self.jsonData(seal) else { return nil }
        var founders = ValueTypeList()
        for founder in definition.founders {
            founders.append(.object(GroupEntitySchema.object {
                $0["uuid"] = .string(founder.uuid)
                $0["name"] = .string(Self.displayName(of: founder, bound.messages))
            }))
        }
        let openUntil = bound.entry.state.genesisOpenUntil.map(IdentityLinkProtocolService.iso8601)
        return .object(GroupEntitySchema.object {
            $0[GenesisField.sealJSON] = .data(sealJSON)
            $0[GenesisField.sealHash] = .string(expected.base64EncodedString())
            $0[GenesisField.founders] = .list(founders)
            $0[GenesisField.signedBy] = .list(seal.signatures.map { .string($0.founder.uuid) })
            $0[GenesisField.genesisOpenUntil] = openUntil.map(ValueType.string) ?? .null
        })
    }

    /// One founder's signature on the seal, made with the requester's own
    /// key. When every founder has signed, the seal goes to the vault cell,
    /// which creates the group.
    private func createGenesis(_ payload: Object, requester: Identity, view: VaultView) async throws -> ValueType {
        let phase = self.phase(view)
        guard phase == .awaitingGenesis, let bound = view.bound else {
            throw Self.notReady(phase)
        }
        let definition = bound.definition
        guard let unsigned = try? definition.unsignedSeal(),
              let expected = try? unsigned.sealHash() else {
            throw GroupEntityCellError.notReady(.sealNotExpected)
        }
        // The founder says which seal they read. It must be the one the
        // definition derives.
        let offered: Data?
        switch payload[GenesisField.sealHash] {
        case .string(let text)?: offered = Data(base64Encoded: text)
        case .data(let data)?: offered = data
        default: throw GroupEntityCellError.invalidPayload("sealHash_missing")
        }
        guard offered == expected else {
            throw GroupEntityCellError.invalidPayload("seal_not_expected")
        }
        guard let presented = Self.presented(requester),
              let founder = definition.founders.first(where: { GroupKeyMaterial.same($0, presented) }) else {
            throw GroupEntityCellError.refused("not_a_founder")
        }
        // The seal names the founder as the definition does, label included,
        // and the signature covers that. An identity whose label has changed
        // since cannot sign it; it is told so.
        guard founder == presented else {
            throw GroupEntityCellError.refused(GroupEntityRefusal.ownerDescriptorLabelDiffers.rawValue)
        }

        var seal = read { $0.pendingSeal } ?? unsigned
        do {
            try await seal.sign(as: requester, now: bound.context.now)
        } catch {
            throw GroupEntityCellError.refused("seal_signing_failed")
        }
        write { $0.pendingSeal = seal }
        let signedBy = ValueType.list(seal.signatures.map { .string($0.founder.uuid) })
        let everyoneSigned = definition.founders.allSatisfy { founder in
            seal.signatures.contains { $0.founder == founder }
        }
        guard everyoneSigned else {
            return .object(GroupEntitySchema.object {
                $0[GenesisField.created] = .bool(false)
                $0[GenesisField.signedBy] = signedBy
            })
        }

        do {
            let (vault, owner) = try await vault(bound)
            _ = try await vault.set(
                keypath: OrganizationVaultCellContract.genesis,
                value: .object([OrganizationVaultCell.sealJSONField: .data(try JSONEncoder().encode(seal))]),
                requester: owner
            )
        } catch {
            throw Self.mapped(error)
        }
        write {
            $0.pendingSeal = nil
            $0.started = true
        }
        // The group exists from here. The log's own note of it is stored now
        // if storage answers, and with the next mutation if it does not.
        var next = read { $0.log }
        if (try? next.append(
            GroupProposalEventKind.genesis,
            proposalID: nil,
            actorUUID: requester.uuid,
            detail: expected.base64EncodedString(),
            now: bound.context.now
        )) != nil {
            do {
                try await persistLog(next)
            } catch {
                write { $0.log = next }
            }
        }
        emit(Self.genesisCreatedTopic, [GenesisField.sealHash: .string(expected.base64EncodedString())])
        return .object(GroupEntitySchema.object {
            $0[GenesisField.created] = .bool(true)
            $0[GenesisField.signedBy] = signedBy
        })
    }
}
