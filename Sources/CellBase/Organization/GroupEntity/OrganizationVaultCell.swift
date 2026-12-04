// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

// The cell that holds a group's organization vault.
//
// Which group it holds is not in its storage and not in a process static. At
// every access the cell proves its owner key against the identity vault of
// the host of its own resolver, and looks its group up in that resolver's
// table by the key's fingerprint. The host has recorded which cell is the
// group's vault; any other cell that finds the entry is refused. The anchor
// the cell has stored can only make it refuse (`group_binding_mismatch`): it
// never selects a group. With no entry the cell answers `not_registered`, and
// starts once the entry is there.
//
// Its persisted state is the vault's snapshot as raw bytes, which the cell
// stores and reads back but never trusts: what a stored snapshot must match
// comes from the group's definition in the table. A snapshot that does not
// match, does not decode or is missing outside the genesis window gives a
// refused phase with a fixed code, never a new group and never a cell that
// cannot load. Every write is a verified persist: written, read back through
// storage and compared, or reported as not stored.
//
// `state`, `ledger`, `genesis`, `propose` and `sign` are answered to the cell
// owner's proof of key control only. No template grant covers them, so no
// Agreement can. The template carries three grants, `operate.state`,
// `operate.stop` and `operate.resume`, and its condition admits one
// requester: the node owner. That contract stops and resumes the vault and
// reads nothing else.

public enum OrganizationVaultCellError: Error, Equatable, Sendable {
    /// The key needs another phase. The code says why the vault is refused,
    /// and is the code `state` shows; nil when it is not refused (for example
    /// `genesis` on a group that already exists).
    case notReady(GroupEntityRefusal?)
    case stopped
    case invalidPayload(String)
    case persistenceUnavailable
    /// A signing call is in progress. Nothing was signed; ask again.
    case retry
    /// A resume was asked for and the node ledger holds no stop to lift. A
    /// stop that is only in the cell's file stays: stop again, so the ledger
    /// holds it, then resume.
    case stopNotRecorded

    public var reasonCode: String {
        switch self {
        case .notReady(let refusal): return refusal?.rawValue ?? "wrong_phase"
        case .stopped: return "stopped"
        case .invalidPayload(let code): return code
        case .persistenceUnavailable: return "persistence_unavailable"
        case .retry: return "retry"
        case .stopNotRecorded: return "stop_not_recorded"
        }
    }
}

public final class OrganizationVaultCell: GeneralCell, MeddleOperationAuthorizationRequirementProviding,
    VerifiablePersistedState {
    public enum Phase: Equatable, Sendable {
        case awaitingGenesis
        case ready
        case refused(GroupEntityRefusal)
        case storeFailed

        var name: String {
            switch self {
            case .awaitingGenesis: return "awaitingGenesis"
            case .ready: return "ready"
            case .refused: return "refused"
            case .storeFailed: return "storeFailed"
            }
        }
    }

    struct StopRecord: Codable, Equatable, Sendable {
        var receiptID: String
        var at: String
        var byUUID: String
        var reason: String
    }

    /// Fields of the `state` value.
    enum StateField {
        static let phase = "phase"
        static let refusal = "refusal"
        static let stopped = "stopped"
        static let sealHash = "sealHash"
        static let policyVersion = "policyVersion"
        static let policyHash = "policyHash"
        static let statusSequence = "statusSequence"
        static let journalCount = "journalCount"
        static let issuedCount = "issuedCount"
        static let keyIsExportable = "keyIsExportable"
        static let issuerDID = "issuerDID"
        static let credentialType = "credentialType"
        static let genesisOpen = "genesisOpen"
        /// Present, and true, only on a test host.
        static let testHost = "testHost"
        /// All a reader gets while the vault is refused or its store failed,
        /// on a production host. A test host adds `testHost`.
        static let refusedFields: Set<String> = [phase, refusal, stopped, keyIsExportable]
    }

    /// Payload field of `genesis`: the signed seal as the JSON bytes the
    /// founders signed over.
    static let sealJSONField = "sealJSON"

    /// Fields of `propose` and `sign`. Proposal, bundle, payload and
    /// descriptors cross the cell boundary as the JSON bytes they were hashed
    /// from, never as objects.
    enum ActionField {
        static let kind = "kind"
        static let proposer = "proposer"
        static let subject = "subject"
        static let role = "role"
        static let cohort = "cohort"
        static let validUntil = "validUntil"
        static let credentialIDs = "credentialIDs"
        static let policyJSON = "policyJSON"
        static let proposalJSON = "proposalJSON"
        static let payloadJSON = "payloadJSON"
        static let summary = "summary"
        static let bundleJSON = "bundleJSON"
        static let resultJSON = "resultJSON"
        static let journalSequence = "journalSequence"
    }

    /// Fields of the `ledger` value.
    enum LedgerField {
        static let policyJSON = "policyJSON"
        static let policyVersion = "policyVersion"
        static let policyHash = "policyHash"
        static let members = "members"
        static let journal = "journal"
        static let statusListJSON = "statusListJSON"
        /// The custodian's signed statement that the list is current
        /// (`GroupStatusFreshness`), as JSON bytes. Absent when the
        /// custodian could not sign one.
        static let statusFreshnessJSON = "statusFreshnessJSON"
        static let statusSequence = "statusSequence"
        static let revokedCredentialIDs = "revokedCredentialIDs"
        static let credentials = "credentials"
        static let id = "id"
        static let credentialJSON = "credentialJSON"
        static let revoked = "revoked"
    }

    /// Fields of `operate.state`, `operate.stop` and `operate.resume`.
    enum OperateField {
        static let phase = "phase"
        static let refusal = "refusal"
        static let stopped = "stopped"
        static let stoppedAt = "stoppedAt"
        /// Whether the node ledger holds the stop. A stop it does not hold
        /// is in the cell's file only, and cannot be lifted by a resume.
        static let recorded = "recorded"
        static let reason = "reason"
        static let receiptID = "receiptID"
        /// Present, and true, only on a test host.
        static let testHost = "testHost"
        /// All the operator's contract can read on a production host. A test
        /// host adds `testHost`.
        static let stateFields: Set<String> = [phase, refusal, stopped, stoppedAt, recorded]
    }

    static let stopReasonLength = GroupLedgerRecord.reasonLengths
    static let stoppedTopic = "vault.operate.stopped"
    static let resumedTopic = "vault.operate.resumed"

    /// The template's only condition: the vault's own answer to "is this
    /// requester the node owner".
    static let operatorCondition = LookupCondition(
        keypath: "target.\(OrganizationVaultCellContract.operatorAdmission)",
        expectedValue: .bool(true)
    )

    /// The operator template's grants: the three `operate.*` keys and
    /// nothing else.
    static let operatorGrants: [(keypath: String, permission: String, description: String)] = [
        (OrganizationVaultCellContract.operateState, "r---", "Read whether the organization vault is stopped"),
        (OrganizationVaultCellContract.operateStop, "-w--", "Stop the organization vault"),
        (OrganizationVaultCellContract.operateResume, "-w--", "Resume the organization vault"),
    ]

    private enum CodingKeys: String, CodingKey {
        case snapshotData
        case stop
        case groupAnchorID
    }

    /// What the cell file holds besides GeneralCell's own fields.
    private struct Stored: Equatable {
        var snapshotData: Data?
        /// The snapshot field as it was found, when it is there and is not
        /// bytes. `snapshotData` is then empty bytes, which no snapshot
        /// decodes from. Kept only so a write puts the field back as found.
        var snapshotFieldAsFound: StoredJSONValue?
        var stop: StopRecord?
        /// The anchor of the group the cell found itself bound to, written
        /// with the first change after that. It selects nothing: a group it
        /// does not agree with is refused.
        var groupAnchorID: String?

        init(
            snapshotData: Data?, snapshotFieldAsFound: StoredJSONValue? = nil, stop: StopRecord?,
            groupAnchorID: String?
        ) {
            self.snapshotData = snapshotData
            self.snapshotFieldAsFound = snapshotFieldAsFound
            self.stop = stop
            self.groupAnchorID = groupAnchorID
        }
    }

    /// A JSON value held as it was read. Used for one thing: a stored
    /// snapshot field that is not bytes is written back as it was found.
    private indirect enum StoredJSONValue: Codable, Equatable {
        case null
        case bool(Bool)
        case integer(Int64)
        case unsigned(UInt64)
        case number(Double)
        case string(String)
        case list([StoredJSONValue])
        case object([String: StoredJSONValue])

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if container.decodeNil() {
                self = .null
            } else if let value = try? container.decode(Bool.self) {
                self = .bool(value)
            } else if let value = try? container.decode(Int64.self) {
                self = .integer(value)
            } else if let value = try? container.decode(UInt64.self) {
                self = .unsigned(value)
            } else if let value = try? container.decode(Double.self) {
                self = .number(value)
            } else if let value = try? container.decode(String.self) {
                self = .string(value)
            } else if let value = try? container.decode([StoredJSONValue].self) {
                self = .list(value)
            } else {
                self = .object(try container.decode([String: StoredJSONValue].self))
            }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .null: try container.encodeNil()
            case .bool(let value): try container.encode(value)
            case .integer(let value): try container.encode(value)
            case .unsigned(let value): try container.encode(value)
            case .number(let value): try container.encode(value)
            case .string(let value): try container.encode(value)
            case .list(let value): try container.encode(value)
            case .object(let value): try container.encode(value)
            }
        }
    }

    private struct Runtime {
        var committed: Stored
        /// Set only while a write is on its way to storage. `encode` writes
        /// it; reads never see it.
        var pending: Stored?
        /// Meaningful once `started`. Until then the cell answers from its
        /// binding alone.
        var phase: Phase = .refused(.restoreFailed)
        /// True once the start sequence has run with the cell bound to its
        /// group.
        var started = false
        /// The anchor of the group the cell was last found bound to.
        var boundAnchorID: String?
        var vault: OrganizationVault?
        var custodian: (any OrganizationKeyCustodian)?
        var keyIsExportable: Bool?
        /// True while `sign` is at work. A second `sign` is told to retry.
        var signing = false
        /// True once this cell has held a verified vault in this process.
        /// Storage that is empty after that has lost the group; it is not a
        /// group to create.
        var hasHeldVault = false
        var heartbeat: Task<Void, Never>?
        /// The last statement that the status list is current, signed by the
        /// custodian. Not stored: a restart signs a new one.
        var freshness: GroupStatusFreshness?
        /// Sends on the cell's own feed. Made while the bindings are
        /// installed; it takes no caller's authority.
        var emit: ((FlowElement) -> Void)?
    }

    private let lock = NSLock()
    private var runtime: Runtime
    private let gate = GroupMutationGate()

    public required init(owner: Identity) async {
        runtime = Runtime(committed: Stored(snapshotData: nil, stop: nil, groupAnchorID: nil))
        await super.init(owner: owner)
        // GeneralCell installs the bindings before the first access.
    }

    /// Reads the bytes and never decodes the snapshot, so a damaged snapshot
    /// cannot make the cell undecodable.
    public required init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        var snapshotData: Data?
        var snapshotFieldAsFound: StoredJSONValue?
        if container.contains(.snapshotData), (try? container.decodeNil(forKey: .snapshotData)) != true {
            if let data = try? container.decode(Data.self, forKey: .snapshotData) {
                snapshotData = data
            } else {
                // A field that is there but is not bytes is a damaged
                // snapshot, not an absent one: absent could open genesis. It
                // is held as found, so that a later write (a stop) does not
                // replace it with an empty field. A value that cannot even
                // be held makes the cell unavailable.
                snapshotFieldAsFound = try container.decode(StoredJSONValue.self, forKey: .snapshotData)
                snapshotData = Data()
            }
        }
        // A stop that cannot be read must not become "not stopped", and an
        // anchor that cannot be read must not become "bound to nothing yet".
        let stop = try container.decodeIfPresent(StopRecord.self, forKey: .stop)
        let groupAnchorID = try container.decodeIfPresent(String.self, forKey: .groupAnchorID)
        runtime = Runtime(committed: Stored(
            snapshotData: snapshotData,
            snapshotFieldAsFound: snapshotFieldAsFound,
            stop: stop,
            groupAnchorID: groupAnchorID
        ))
        try super.init(from: decoder)
    }

    deinit {
        lock.lock()
        let heartbeat = runtime.heartbeat
        lock.unlock()
        heartbeat?.cancel()
    }

    public override func encode(to encoder: Encoder) throws {
        try super.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        let stored = read { $0.pending ?? $0.committed }
        if let asFound = stored.snapshotFieldAsFound {
            try container.encode(asFound, forKey: .snapshotData)
        } else {
            try container.encodeIfPresent(stored.snapshotData, forKey: .snapshotData)
        }
        try container.encodeIfPresent(stored.stop, forKey: .stop)
        try container.encodeIfPresent(stored.groupAnchorID, forKey: .groupAnchorID)
    }

    // MARK: Verified persist

    private struct DigestForm: Encodable {
        var uuid: String
        var ownerUUID: String
        var ownerKey: String?
        var snapshotData: Data?
        var snapshotFieldAsFound: StoredJSONValue?
        var stop: StopRecord?
        var groupAnchorID: String?
    }

    /// Over what `encode(to:)` writes of the cell's own: the snapshot bytes
    /// (or the field as found), the stop and the anchor, with the cell's
    /// identity. The same on the live cell and on the copy read back.
    public func persistedStateDigest() throws -> Data {
        let stored = read { $0.pending ?? $0.committed }
        let owner = storedOwnerIdentity
        let form = DigestForm(
            uuid: uuid,
            ownerUUID: owner.uuid,
            ownerKey: owner.signingPublicKeyFingerprint,
            snapshotData: stored.snapshotData,
            snapshotFieldAsFound: stored.snapshotFieldAsFound,
            stop: stored.stop,
            groupAnchorID: stored.groupAnchorID
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var message = Data("haven.group.vault-cell-state.v1\n".utf8)
        message.append(try encoder.encode(form))
        return Data(SHA256.hash(data: message))
    }

    // MARK: State access

    private func read<T>(_ body: (Runtime) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(runtime)
    }

    private func write<T>(_ body: (inout Runtime) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&runtime)
    }

    /// The snapshot bytes storage is known to hold.
    var persistedSnapshotData: Data? {
        read { $0.committed.snapshotData }
    }

    var stopRecord: StopRecord? {
        read { $0.committed.stop }
    }

    /// True while a `sign` call has been admitted and has not returned.
    var signInFlight: Bool {
        read { $0.signing }
    }

    /// The anchor the cell file holds, or will hold after its next write.
    var storedGroupAnchorID: String? {
        read { $0.committed.groupAnchorID }
    }

    // MARK: Binding

    /// The cell's group and its host, as found now.
    private struct Bound {
        let entry: GroupTableEntry
        let context: GroupHostContext

        var definition: GroupDefinition { entry.definition }
    }

    private enum Binding {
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

    /// Finds the cell's group. Run at every access, never once: an entry
    /// that arrives later is found, and one that no longer fits refuses.
    ///
    /// Nothing the cell has stored takes part in the lookup. The stored
    /// anchor is compared afterwards and can only refuse.
    private func binding() async -> Binding {
        guard let resolver = owningResolver,
              let context = resolver.groupTable.hostContext else {
            return .unbound(.notRegistered, nil)
        }
        // The owner key is proven against the host's identity vault before
        // it is used to look anything up.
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
        // recorded as the vault is the vault.
        guard let recorded = entry.state.vaultCellUUID else {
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

    /// The binding, with the start sequence run once the cell is bound to a
    /// group that is not refused. Not for callers that hold the gate.
    private func access() async -> Binding {
        let binding = await binding()
        guard case .bound(let bound) = binding, bound.entry.state.refusal == nil,
              read({ $0.started }) == false else {
            return binding
        }
        await gate.acquire()
        if read({ $0.started }) == false {
            let outcome = await start(from: read { $0.committed.snapshotData }, bound)
            write {
                $0.phase = outcome.phase
                $0.vault = outcome.vault
                $0.custodian = outcome.custodian
                $0.keyIsExportable = outcome.keyIsExportable
                $0.started = true
                if outcome.phase == .ready {
                    $0.hasHeldVault = true
                }
            }
            if case .refused(let code) = outcome.phase {
                CellBase.diagnosticLog(
                    "OrganizationVaultCell \(uuid) refused to start: \(code.rawValue)",
                    domain: .lifecycle
                )
            }
            if outcome.phase == .ready {
                startHeartbeat(interval: bound.context.heartbeatInterval)
            }
        }
        await gate.release()
        return binding
    }

    /// Runs the start sequence now when the cell is bound. The host calls it
    /// after it has bound the cell, so a restored vault offers its status
    /// list without waiting for a caller.
    func startIfBound() async {
        try? await ensureRuntimeReady()
        _ = await access()
    }

    /// The seal of the group this cell holds, once it is founded and ready.
    /// Public data: the founders' signatures over the definition's seal.
    func foundedSeal() async -> OrganizationGenesisSeal? {
        guard case .ready = phase(await access()), let vault = read({ $0.vault }) else { return nil }
        return vault.seal
    }

    /// The phase as a reader sees it now.
    func currentPhase() async -> Phase {
        phase(await access())
    }

    /// Whether the group's genesis window is open now: the host's reading of
    /// the group's trust anchor, at the host's clock. Closed for good once
    /// the node has recorded that the group was created, as the host passed
    /// it on.
    private func genesisWindowIsOpen(_ bound: Bound) -> Bool {
        guard bound.entry.state.genesisRecorded == false,
              bound.definition.founders.isEmpty == false,
              let until = bound.entry.state.genesisOpenUntil else {
            return false
        }
        return bound.context.now < until
    }

    /// Whether empty storage may become the group now: the window is open,
    /// and this cell has not held the group's verified vault in this
    /// process. A cell file that has lost its snapshot after that is missing
    /// storage.
    private func genesisIsOpen(_ bound: Bound) -> Bool {
        read({ $0.hasHeldVault }) == false && genesisWindowIsOpen(bound)
    }

    /// A cell with no group is refused with the reason it has none. A group
    /// the host holds a refusal against is refused with that. Otherwise the
    /// phase the start sequence gave; an empty vault outside the genesis
    /// window is refused like any other empty storage.
    private func phase(_ binding: Binding) -> Phase {
        switch binding {
        case .unbound(let code, _):
            return .refused(code)
        case .bound(let bound):
            if let code = bound.entry.state.refusal {
                return .refused(code)
            }
            let (phase, started) = read { ($0.phase, $0.started) }
            guard started else {
                return .refused(.restoreFailed)
            }
            if phase == .awaitingGenesis, genesisIsOpen(bound) == false {
                return .refused(.snapshotMissing)
            }
            return phase
        }
    }

    /// Stopped by the cell's own record, or by a stop the host holds for
    /// the group: the node ledger's, or the configuration's. Any one is
    /// enough: stripping one does not lift another.
    ///
    /// `binding` is the table as it was read, so a mutation asks with a
    /// binding it read after it got the gate.
    private func isStopped(_ binding: Binding) -> Bool {
        if read({ $0.committed.stop }) != nil { return true }
        guard let state = binding.bound?.entry.state else { return false }
        return state.stop != nil || state.configuredStop != nil
    }

    private func requireBound(_ binding: Binding) throws -> Bound {
        switch binding {
        case .bound(let bound): return bound
        case .unbound(let code, _): throw OrganizationVaultCellError.notReady(code)
        }
    }

    // MARK: Start

    /// Sets the template and the keys. The start sequence is not run here:
    /// it needs the cell's group, which may arrive later, and a throw from
    /// this method would keep the cell from loading at all.
    public override func installCellRuntimeBindingsForAccess() async throws {
        let owner = storedOwnerIdentity
        // The template is the operator's and nothing else: one condition
        // only the node owner meets, and the three operate grants. A
        // contract carries a subset of these, so none can reach `state`,
        // `ledger`, `genesis`, `propose` or `sign`.
        agreementAdmissionPolicy = .automaticWhenConditionsMet
        agreementTemplate.conditions = [Self.operatorCondition]
        agreementTemplate.grants = Self.operatorGrants.map {
            Grant($0.description, keypath: $0.keypath, permission: $0.permission)
        }
        // An identity linked to the owner must not pass as the owner here.
        await IdentityLinkRegistry.shared.markOrganization(ownerUUID: owner.uuid, machineIdentityUUIDs: [])

        await setupKeys(owner: owner)
        let emit = await makeCellOwnedFlowEmitterForRuntimeBinding(requester: owner)
        write { $0.emit = emit }
    }

    private struct StartOutcome {
        var phase: Phase
        var vault: OrganizationVault?
        var custodian: (any OrganizationKeyCustodian)?
        var keyIsExportable: Bool?

        static func refused(
            _ code: GroupEntityRefusal, custodian: (any OrganizationKeyCustodian)? = nil,
            keyIsExportable: Bool? = nil
        ) -> StartOutcome {
            StartOutcome(
                phase: .refused(code), vault: nil, custodian: custodian,
                keyIsExportable: keyIsExportable ?? custodian?.keyIsExportable)
        }
    }

    /// The start sequence, for a cell that is bound. The first condition
    /// that holds decides. Nothing is persisted here: restoring a vault
    /// signs nothing and never calls the store.
    private func start(from snapshotData: Data?, _ bound: Bound) async -> StartOutcome {
        let definition = bound.definition
        // The custodian comes from the host's custody, which looks the key
        // up and never makes one. It is never asked to sign here: the group
        // key signs only what the owners approved.
        let custodian: any OrganizationKeyCustodian
        do {
            custodian = try await bound.entry.adapters.custody.verifiedCustodian(for: definition)
        } catch let refused as GroupEntityRefused {
            // Refused for being a software key: the reader is told it is one.
            return .refused(
                refused.code,
                keyIsExportable: refused.code == .softwareKeyNotAllowed ? true : nil)
        } catch {
            return .refused(.custodianUnavailable)
        }
        // A test host runs no group that requires a key it cannot export.
        if bound.context.isTestHost, definition.keyCustody == .nonExportableRequired {
            return .refused(.softwareKeyNotAllowed, custodian: custodian)
        }

        guard let snapshotData else {
            // Empty storage. Whether that may become the group is decided
            // at each access, from the window and the clock.
            return StartOutcome(
                phase: .awaitingGenesis, vault: nil, custodian: custodian,
                keyIsExportable: custodian.keyIsExportable)
        }
        guard let snapshot = try? JSONDecoder().decode(OrganizationVaultSnapshot.self, from: snapshotData) else {
            return .refused(.snapshotUndecodable, custodian: custodian)
        }
        // With no founders in the definition there is no seal to expect, so
        // no stored snapshot can be the expected one.
        guard let expectedSealHash = try? definition.expectedSealHash() else {
            return .refused(.sealNotExpected, custodian: custodian)
        }
        let vault: OrganizationVault
        do {
            vault = try await OrganizationVault(
                restoring: snapshot,
                expectedSealHash: expectedSealHash,
                credentialType: definition.credentialType,
                custodian: custodian,
                store: makeStore()
            )
        } catch {
            return .refused(GroupEntityRefusal(error), custodian: custodian)
        }
        // The node mirrors the status list from here. A node that already
        // holds a newer list than the stored one has seen this vault further
        // along than its storage says.
        guard await offerStatusList(of: vault) else {
            return .refused(.statusListInvalid, custodian: custodian)
        }
        return StartOutcome(
            phase: .ready, vault: vault, custodian: custodian, keyIsExportable: custodian.keyIsExportable)
    }

    /// The mirror's freshness is wall time in this process, so the registry's
    /// own clock is used.
    private func offerStatusList(of vault: OrganizationVault) async -> Bool {
        guard let list = await vault.statusList else { return false }
        do {
            try await CredentialStatusRegistry.shared.accept(list)
            return true
        } catch {
            return false
        }
    }

    // MARK: Persistence

    /// Called by the vault after every change and before it hands out the
    /// signed result.
    private func makeStore() -> OrganizationVaultStore {
        { [weak self] snapshot in
            guard let self else { throw OrganizationVaultCellError.persistenceUnavailable }
            // Whatever goes wrong here, the vault is told one thing: the
            // state was not stored.
            guard let data = try? Self.jsonData(snapshot) else {
                throw OrganizationVaultCellError.persistenceUnavailable
            }
            let (stop, anchorID) = self.read { ($0.committed.stop, $0.committed.groupAnchorID ?? $0.boundAnchorID) }
            try await self.persist(Stored(snapshotData: data, stop: stop, groupAnchorID: anchorID))
        }
    }

    /// The bytes that cross the cell boundary and go to storage.
    private static func jsonData<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    /// Sets the pending state and has the cell's own resolver write it, read
    /// it back through storage and compare. Anything but a confirmed write
    /// is `persistenceUnavailable`, and the committed state stays what it
    /// was.
    ///
    /// When storage took the write and the read-back did not confirm it,
    /// what storage holds is not known. The vault in memory is then dropped
    /// (`storeFailed`), and the next call starts again from what storage
    /// holds.
    private func persist(_ next: Stored) async throws {
        write { $0.pending = next }
        guard let resolver = owningResolver else {
            write { $0.pending = nil }
            throw OrganizationVaultCellError.persistenceUnavailable
        }
        do {
            try await resolver.persistCellSnapshotVerified(self)
        } catch {
            write { $0.pending = nil }
            if let failure = error as? CellPersistVerificationError, failure.storedSnapshotMayHaveBeenReplaced,
               read({ $0.started }) {
                enterStoreFailed()
            }
            throw OrganizationVaultCellError.persistenceUnavailable
        }
        write {
            $0.committed = next
            $0.pending = nil
        }
    }

    // MARK: Access

    public func meddleAuthorizationRequirement(
        for method: ExploreContractMethod,
        keypath: String
    ) async throws -> String? {
        method == .set && Self.registeredOwnerMutations.contains(keypath) ? Self.ownerMutationAccess : nil
    }

    /// The owner-only mutations this cell has registered a contract for.
    private static let registeredOwnerMutations = OrganizationVaultCellContract.ownerOnlyMutations

    /// Open before an Agreement exists: the probe the template's condition
    /// reads. It answers with a boolean and proves key control first.
    public override func validateCellSpecificAccess(
        _ requestedAccess: String,
        at keypath: String,
        for identity: Identity
    ) async -> Bool {
        requestedAccess == "r---" && keypath == OrganizationVaultCellContract.operatorAdmission
    }
    private static let ownerMutationAccess = "-w-s"

    /// True only for the cell owner's own proof of key control. A contract, a
    /// cell-specific rule or an identity linked to the owner does not pass.
    private func ownerProofDecision(
        _ access: String,
        at key: String,
        for requester: Identity
    ) async -> (allowed: Bool, decision: CellAuthorizationDecision) {
        let decision = await authorizationDecision(requestedAccess: access, at: key, for: requester)
        let allowed = decision.allowed
            && decision.path == .ownerProof
            && decision.reasonCode != "linked_identity_proof"
        return (allowed, decision)
    }

    private func ownerProofRequired(_ decision: CellAuthorizationDecision) -> CellAuthorizationError {
        .denied(CellAuthorizationDecision(
            allowed: false,
            path: .deniedNoGrant,
            reason: "Cell owner proof required",
            request: decision.request,
            reasonCode: "agreement_or_proof_required"
        ))
    }

    /// True only for the node owner acting through the operator contract:
    /// the grant is in a signed contract, the requester's key is the node
    /// owner's as the host of this cell's resolver holds it, and the
    /// requester proves control of that key.
    private func operatorDecision(
        _ access: String,
        at key: String,
        for requester: Identity
    ) async -> (allowed: Bool, decision: CellAuthorizationDecision) {
        let decision = await authorizationDecision(requestedAccess: access, at: key, for: requester)
        guard decision.allowed, decision.path == .signedContract else {
            return (false, decision)
        }
        return (await isOperator(requester), decision)
    }

    /// With no host on the cell's resolver nobody is the operator.
    private func isOperator(_ requester: Identity) async -> Bool {
        guard let operatorKey = owningResolver?.groupTable.hostContext?.nodeOwnerKey,
              let presented = try? IdentityLinkProtocolService.descriptor(for: requester),
              GroupKeyMaterial.same(presented, operatorKey) else {
            return false
        }
        return await verifyRequesterIdentityControl(requester)
    }

    private func operatorContractRequired(_ decision: CellAuthorizationDecision) -> CellAuthorizationError {
        .denied(CellAuthorizationDecision(
            allowed: false,
            path: .deniedNoGrant,
            reason: "Operator contract required",
            request: decision.request,
            reasonCode: "operator_contract_required"
        ))
    }

    private func withGate<T>(_ body: () async throws -> T) async throws -> T {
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

    private func setupKeys(owner: Identity) async {
        await registerExploreContract(
            requester: owner,
            key: OrganizationVaultCellContract.state,
            method: .get,
            returns: Self.stateSchema,
            permissions: ["r---"],
            description: .string("Phase of the organization vault. Cell owner proof required.")
        )
        await addInterceptForGet(requester: owner, key: OrganizationVaultCellContract.state) { [weak self] _, requester in
            guard let self else { return .string("failure") }
            guard await self.ownerProofDecision("r---", at: OrganizationVaultCellContract.state, for: requester).allowed else {
                return .string("denied")
            }
            return await self.stateValue(await self.access())
        }

        await registerExploreContract(
            requester: owner,
            key: OrganizationVaultCellContract.ledger,
            method: .get,
            returns: Self.ledgerSchema,
            permissions: ["r---"],
            description: .string("Policy in force, journal, status list and issued credentials. Cell owner proof required.")
        )
        await addInterceptForGet(requester: owner, key: OrganizationVaultCellContract.ledger) { [weak self] _, requester in
            guard let self else { return .string("failure") }
            guard await self.ownerProofDecision("r---", at: OrganizationVaultCellContract.ledger, for: requester).allowed else {
                return .string("denied")
            }
            return try await self.ledgerValue(await self.access())
        }

        await registerOwnerMutation(
            owner: owner,
            key: OrganizationVaultCellContract.genesis,
            input: ExploreContract.objectSchema(
                properties: [Self.sealJSONField: ExploreContract.schema(
                    type: "data",
                    description: "The seal every founder has signed, as JSON bytes."
                )],
                requiredKeys: [Self.sealJSONField]
            ),
            returns: Self.stateSchema,
            description: "Creates the group from the seal its definition expects. Cell owner proof required."
        ) { cell, payload in
            // The start sequence runs before the gate is taken. What the
            // table says is read after: a stop or a refusal that landed
            // while this call waited is seen.
            _ = await cell.access()
            return try await cell.withGate { try await cell.genesis(payload, await cell.binding()) }
        }

        await registerOwnerMutation(
            owner: owner,
            key: OrganizationVaultCellContract.propose,
            input: Self.proposeInputSchema,
            returns: Self.proposeResultSchema,
            description: "Builds a proposal and its payload from the vault's own state. Nothing is signed. Cell owner proof required."
        ) { cell, payload in
            try await cell.propose(payload, await cell.access())
        }

        await registerOwnerMutation(
            owner: owner,
            key: OrganizationVaultCellContract.sign,
            input: Self.signInputSchema,
            returns: Self.signResultSchema,
            description: "Signs the payload the owners approved, if the bundle binds the organization. Cell owner proof required."
        ) { cell, payload in
            _ = await cell.access()
            return try await cell.sign(payload)
        }

        await setupOperatorKeys(owner: owner)
    }

    /// An owner-only set: declared `-w-s`, and answered only to the cell
    /// owner's own proof.
    private func registerOwnerMutation(
        owner: Identity,
        key: String,
        input: ValueType,
        returns: ValueType,
        description: String,
        _ body: @escaping @Sendable (OrganizationVaultCell, ValueType) async throws -> ValueType
    ) async {
        await registerExploreContract(
            requester: owner,
            key: key,
            method: .set,
            input: input,
            returns: returns,
            permissions: [Self.ownerMutationAccess],
            description: .string(description)
        )
        await addInterceptForSet(requester: owner, key: key) { [weak self] _, payload, requester in
            guard let self else { return .null }
            let proof = await self.ownerProofDecision(Self.ownerMutationAccess, at: key, for: requester)
            guard proof.allowed else {
                throw self.ownerProofRequired(proof.decision)
            }
            return try await body(self, payload)
        }
    }

    private func setupOperatorKeys(owner: Identity) async {
        await registerExploreContract(
            requester: owner,
            key: OrganizationVaultCellContract.operatorAdmission,
            method: .get,
            returns: ExploreContract.schema(type: "bool"),
            permissions: ["r---"],
            description: .string("True when the requester is the node owner and proves control of that key.")
        )
        await addInterceptForGet(requester: owner, key: OrganizationVaultCellContract.operatorAdmission) { [weak self] _, requester in
            guard let self else { return .bool(false) }
            return .bool(await self.isOperator(requester))
        }

        await registerExploreContract(
            requester: owner,
            key: OrganizationVaultCellContract.operateState,
            method: .get,
            returns: Self.operateStateSchema,
            permissions: ["r---"],
            description: .string("Whether the vault is stopped. Operator contract required.")
        )
        await addInterceptForGet(requester: owner, key: OrganizationVaultCellContract.operateState) { [weak self] _, requester in
            guard let self else { return .string("failure") }
            guard await self.operatorDecision("r---", at: OrganizationVaultCellContract.operateState, for: requester).allowed else {
                return .string("denied")
            }
            return self.operateStateValue(await self.access())
        }

        await registerExploreContract(
            requester: owner,
            key: OrganizationVaultCellContract.operateStop,
            method: .set,
            input: ExploreContract.objectSchema(
                properties: [OperateField.reason: ExploreContract.schema(
                    type: "string",
                    description: "Why the vault is stopped, 8 to 512 characters."
                )],
                requiredKeys: [OperateField.reason]
            ),
            returns: Self.operateStateSchema,
            permissions: ["-w--"],
            description: .string("Stops the vault: nothing more is proposed or signed. Operator contract required.")
        )
        await addInterceptForSet(requester: owner, key: OrganizationVaultCellContract.operateStop) { [weak self] _, payload, requester in
            guard let self else { return .null }
            let verdict = await self.operatorDecision("-w--", at: OrganizationVaultCellContract.operateStop, for: requester)
            guard verdict.allowed else {
                throw self.operatorContractRequired(verdict.decision)
            }
            _ = await self.access()
            return try await self.withGate {
                try await self.operateStop(payload, requester: requester, await self.binding())
            }
        }

        await registerExploreContract(
            requester: owner,
            key: OrganizationVaultCellContract.operateResume,
            method: .set,
            input: ExploreContract.objectSchema(properties: [:], requiredKeys: []),
            returns: Self.operateStateSchema,
            permissions: ["-w--"],
            description: .string(
                "Lifts a stop the node ledger holds. The vault is verified again before it serves. Operator contract required.")
        )
        await addInterceptForSet(requester: owner, key: OrganizationVaultCellContract.operateResume) { [weak self] _, _, requester in
            guard let self else { return .null }
            let verdict = await self.operatorDecision("-w--", at: OrganizationVaultCellContract.operateResume, for: requester)
            guard verdict.allowed else {
                throw self.operatorContractRequired(verdict.decision)
            }
            _ = await self.access()
            return try await self.withGate { try await self.operateResume(await self.binding()) }
        }
    }

    // MARK: state

    private static var stateSchema: ValueType {
        ExploreContract.objectSchema(properties: GroupEntitySchema.object {
            $0[StateField.phase] = ExploreContract.schema(type: "string")
            $0[StateField.refusal] = GroupEntitySchema.nullable("string", description: "A fixed code, or null.")
            $0[StateField.stopped] = ExploreContract.schema(type: "bool")
            $0[StateField.keyIsExportable] = GroupEntitySchema.nullable("bool")
            $0[StateField.genesisOpen] = ExploreContract.schema(type: "bool")
            $0[StateField.sealHash] = GroupEntitySchema.nullable("string", description: "Base64.")
            $0[StateField.credentialType] = ExploreContract.schema(type: "string")
            $0[StateField.policyVersion] = ExploreContract.schema(type: "integer")
            $0[StateField.policyHash] = ExploreContract.schema(type: "string", description: "Base64.")
            $0[StateField.statusSequence] = ExploreContract.schema(type: "integer")
            $0[StateField.journalCount] = ExploreContract.schema(type: "integer")
            $0[StateField.issuedCount] = ExploreContract.schema(type: "integer")
            $0[StateField.issuerDID] = ExploreContract.schema(type: "string")
            $0[StateField.testHost] = ExploreContract.schema(type: "bool", description: "Present and true on a test host only.")
        }, requiredKeys: [StateField.phase, StateField.refusal, StateField.stopped, StateField.keyIsExportable])
    }

    /// Refused and store-failed states carry four fields and nothing from the
    /// stored snapshot. The other fields come from a vault that verified, or,
    /// before genesis, from the group's definition.
    private func stateValue(_ binding: Binding) async -> ValueType {
        let phase = self.phase(binding)
        let (keyIsExportable, vault) = read { ($0.keyIsExportable, $0.vault) }
        var object = GroupEntitySchema.object {
            $0[StateField.phase] = .string(phase.name)
            $0[StateField.refusal] = .null
            $0[StateField.stopped] = .bool(isStopped(binding))
            $0[StateField.keyIsExportable] = keyIsExportable.map(ValueType.bool) ?? .null
            if binding.context?.isTestHost == true {
                $0[StateField.testHost] = .bool(true)
            }
        }
        switch phase {
        case .refused(let code):
            object[StateField.refusal] = .string(code.rawValue)
        case .storeFailed:
            break
        case .awaitingGenesis:
            object[StateField.genesisOpen] = .bool(true)
            if let definition = binding.bound?.definition, let expected = try? definition.expectedSealHash() {
                object[StateField.sealHash] = .string(expected.base64EncodedString())
                object[StateField.credentialType] = .string(definition.credentialType)
            }
        case .ready:
            guard let bound = binding.bound,
                  let vault,
                  let sealHash = try? vault.seal.sealHash(),
                  let policyHash = try? await vault.policy.policyHash(),
                  let issuerDID = try? await vault.issuerDID() else {
                // A ready phase without a readable vault is not shown as ready.
                object[StateField.phase] = .string(Phase.refused(.restoreFailed).name)
                object[StateField.refusal] = .string(GroupEntityRefusal.restoreFailed.rawValue)
                return .object(object)
            }
            object[StateField.genesisOpen] = .bool(genesisWindowIsOpen(bound))
            object[StateField.sealHash] = .string(sealHash.base64EncodedString())
            object[StateField.credentialType] = .string(vault.credentialType)
            object[StateField.policyVersion] = .integer(await vault.policy.version)
            object[StateField.policyHash] = .string(policyHash.base64EncodedString())
            object[StateField.statusSequence] = .integer(await vault.statusList?.sequence ?? 0)
            object[StateField.journalCount] = .integer(await vault.journal.count)
            object[StateField.issuedCount] = .integer(await vault.issued.count)
            object[StateField.issuerDID] = .string(issuerDID)
        }
        return .object(object)
    }

    // MARK: genesis

    /// Creates the group. Only from empty storage, only while the group's
    /// genesis window is open, and only with the seal its definition derives.
    private func genesis(_ payload: ValueType, _ binding: Binding) async throws -> ValueType {
        guard isStopped(binding) == false else {
            throw OrganizationVaultCellError.stopped
        }
        // After a write whose read-back did not confirm it, storage decides
        // whether there is a group: an earlier genesis may be on disk.
        try await rebuildFromStorage(binding)
        switch phase(binding) {
        case .awaitingGenesis:
            break
        case .refused(let code):
            throw OrganizationVaultCellError.notReady(code)
        case .ready, .storeFailed:
            throw OrganizationVaultCellError.notReady(nil)
        }
        let bound = try requireBound(binding)
        let definition = bound.definition
        guard let custodian = read({ $0.custodian }) else {
            throw OrganizationVaultCellError.notReady(.custodianUnavailable)
        }
        guard case .object(let object) = payload,
              case .data(let sealJSON)? = object[Self.sealJSONField] else {
            throw OrganizationVaultCellError.invalidPayload("seal_missing")
        }
        guard let seal = try? JSONDecoder().decode(OrganizationGenesisSeal.self, from: sealJSON) else {
            throw OrganizationVaultCellError.invalidPayload("seal_undecodable")
        }
        guard let expected = try? definition.expectedSealHash(),
              let offered = try? seal.sealHash(),
              offered == expected else {
            throw OrganizationVaultCellError.invalidPayload("seal_not_expected")
        }

        let vault: OrganizationVault
        do {
            // The vault verifies every founder's signature, signs the first
            // status list and stores its state before it returns.
            vault = try await OrganizationVault(
                seal: seal,
                initialPolicy: try definition.initialPolicy(),
                custodian: custodian,
                credentialType: definition.credentialType,
                store: makeStore()
            )
        } catch let error as OrganizationVaultCellError {
            throw error
        } catch is OrganizationGenesisError {
            throw OrganizationVaultCellError.invalidPayload("seal_signatures_invalid")
        } catch let error as OrganizationVaultError {
            // The vault did not accept the custodian for this seal.
            throw refuse(GroupEntityRefusal(error))
        } catch {
            // What is left is the custodian's own failure: its key did not
            // answer or could not sign. Start does not ask it to sign, so
            // this is where a key that is there but unusable is found.
            throw refuse(.custodianUnavailable)
        }
        // Same rule as at restore: a node that holds a newer list for this
        // key than the one just signed has seen another vault with it.
        guard await offerStatusList(of: vault) else {
            write { $0.phase = .refused(.statusListInvalid) }
            throw OrganizationVaultCellError.notReady(.statusListInvalid)
        }
        write {
            $0.vault = vault
            $0.phase = .ready
            $0.hasHeldVault = true
        }
        startHeartbeat(interval: bound.context.heartbeatInterval)
        // The node records that the group exists, so its window is closed
        // for good. A ledger that does not take it now is caught up at the
        // next start, from the sealed vault in storage; until then this
        // process holds the vault and will not found the group again.
        if let recorder = bound.context.operatorRecords.current {
            try? await recorder.recordFounded(of: bound.entry.anchor)
        }
        return await stateValue(binding)
    }

    /// The vault is refused from here on, and the caller is told the same
    /// code that `state` now shows.
    private func refuse(_ code: GroupEntityRefusal) -> OrganizationVaultCellError {
        write { $0.phase = .refused(code) }
        CellBase.diagnosticLog(
            "OrganizationVaultCell \(uuid) refused: \(code.rawValue)",
            domain: .lifecycle
        )
        return .notReady(code)
    }

    // MARK: Vault in use

    /// The verified vault, or the reason there is none.
    private func currentVault(_ binding: Binding) throws -> OrganizationVault {
        switch phase(binding) {
        case .ready:
            guard let vault = read({ $0.vault }) else {
                throw OrganizationVaultCellError.notReady(.restoreFailed)
            }
            return vault
        case .refused(let code):
            throw OrganizationVaultCellError.notReady(code)
        case .awaitingGenesis, .storeFailed:
            throw OrganizationVaultCellError.notReady(nil)
        }
    }

    /// As `currentVault`, after a vault whose store failed has been replaced
    /// by one built from what storage holds. Not for callers inside the gate.
    private func readyVault(_ binding: Binding) async throws -> OrganizationVault {
        if read({ $0.phase }) == .storeFailed {
            try await withGate { try await self.rebuildFromStorage(binding) }
        }
        return try currentVault(binding)
    }

    /// A change could not be stored, so a signature may exist that storage
    /// does not hold. The vault that made it signs nothing more and is
    /// dropped.
    private func enterStoreFailed() {
        write {
            $0.phase = .storeFailed
            $0.vault = nil
        }
        CellBase.diagnosticLog(
            "OrganizationVaultCell \(uuid) could not store a change; the vault is dropped until storage answers",
            domain: .lifecycle
        )
    }

    /// Starts again from the cell file, the way a restart would: the stored
    /// snapshot goes through the whole start sequence. Storage that cannot be
    /// read leaves the phase as it is, and so does a cell that has no group
    /// now. Call inside the gate.
    private func rebuildFromStorage(_ binding: Binding) async throws {
        guard read({ $0.phase }) == .storeFailed else { return }
        guard let resolver = owningResolver,
              case .loaded(let loaded) = await resolver.loadTypedEmitCellResultFromOwnStorage(with: uuid),
              let stored = loaded as? OrganizationVaultCell,
              stored.uuid == uuid else {
            throw OrganizationVaultCellError.persistenceUnavailable
        }
        let held = stored.read { $0.committed }
        guard let bound = binding.bound else {
            // No group now, so no start. What storage holds is still what a
            // later write must build on.
            write {
                $0.committed = held
                $0.pending = nil
            }
            return
        }
        // What storage holds is bound by the same rule as what the cell
        // started from: another group's anchor is not adopted.
        if let anchorID = held.groupAnchorID, anchorID != bound.entry.anchor.id {
            write {
                $0.committed = held
                $0.pending = nil
                $0.phase = .refused(.groupBindingMismatch)
            }
            return
        }
        let outcome = await start(from: held.snapshotData, bound)
        write {
            $0.committed = held
            $0.pending = nil
            $0.phase = outcome.phase
            $0.vault = outcome.vault
            if outcome.phase == .ready {
                $0.hasHeldVault = true
            }
            if let custodian = outcome.custodian {
                $0.custodian = custodian
                $0.keyIsExportable = custodian.keyIsExportable
            }
        }
        if outcome.phase == .ready {
            startHeartbeat(interval: bound.context.heartbeatInterval)
        }
    }

    // MARK: Heartbeat

    /// Offers the status list to the node again at the host's heartbeat
    /// interval, so role checks keep answering while the vault is ready. A
    /// stop does not end it: stopping halts the group's actions, it does not
    /// revoke roles.
    private func startHeartbeat(interval: TimeInterval) {
        let task = Task { [weak self] in
            while Task.isCancelled == false {
                do {
                    try await Task.sleep(nanoseconds: UInt64(max(interval, 0.01) * 1_000_000_000))
                } catch {
                    return
                }
                guard let self else { return }
                await self.heartbeatTick()
            }
        }
        let alreadyRunning = write { runtime -> Bool in
            guard runtime.heartbeat == nil else { return true }
            runtime.heartbeat = task
            return false
        }
        if alreadyRunning {
            task.cancel()
        }
    }

    private func heartbeatTick() async {
        let (phase, vault) = read { ($0.phase, $0.vault) }
        guard phase == .ready, let vault else { return }
        // A group the host has refused since offers nothing.
        guard let resolver = owningResolver,
              let fingerprint = storedOwnerIdentity.signingPublicKeyFingerprint,
              let entry = resolver.groupTable.entry(forOwnerKeyFingerprint: fingerprint),
              entry.state.vaultCellUUID == uuid, entry.state.refusal == nil else {
            return
        }
        _ = await offerStatusList(of: vault)
    }

    // MARK: Freshness

    /// The custodian's statement that `list` is current, signed at most
    /// `GroupStatusFreshness.reissueInterval` before `now` on the host's
    /// clock. A new one is signed for a new list, when the one held is
    /// older than that, or when the clock is behind the one held. Nil when
    /// the custodian cannot sign: a mirror elsewhere then takes nothing, and
    /// its checks turn `unknown` once its last list is too old.
    private func currentFreshness(of list: OrganizationRoleStatusList, now: Date) async -> GroupStatusFreshness? {
        if let held = read({ $0.freshness }), held.isAbout(list), let instant = held.attestedInstant,
           instant <= now, now.timeIntervalSince(instant) < GroupStatusFreshness.reissueInterval {
            return held
        }
        guard let custodian = read({ $0.custodian }),
              var statement = try? GroupStatusFreshness(current: list, at: now),
              let payload = try? statement.canonicalPayloadData(),
              let signature = try? await custodian.sign(payload) else {
            return nil
        }
        statement.signature = signature
        // Signed by the custodian of the list's own issuer DID, or not given.
        guard statement.signatureIsValid() else { return nil }
        write { runtime in
            // A statement signed meanwhile for a newer list or a later
            // instant is kept.
            if let other = runtime.freshness,
               other.sequence > list.sequence
                || (other.sequence == list.sequence && (other.attestedInstant ?? .distantPast) > now) {
                return
            }
            runtime.freshness = statement
        }
        return statement
    }

    // MARK: ledger

    private static var ledgerSchema: ValueType {
        ExploreContract.objectSchema(properties: GroupEntitySchema.object {
            $0[LedgerField.policyJSON] = ExploreContract.schema(type: "data", description: "The policy in force, as JSON bytes.")
            $0[LedgerField.policyVersion] = ExploreContract.schema(type: "integer")
            $0[LedgerField.policyHash] = ExploreContract.schema(type: "string", description: "Base64.")
            $0[LedgerField.members] = ExploreContract.schema(type: "list")
            $0[LedgerField.journal] = ExploreContract.schema(type: "list", description: "One entry per signature the vault has made.")
            $0[LedgerField.statusListJSON] = ExploreContract.schema(type: "data", description: "The signed status list, as JSON bytes.")
            $0[LedgerField.statusFreshnessJSON] = ExploreContract.schema(
                type: "data", description: "The custodian's signed statement that the list is current, as JSON bytes.")
            $0[LedgerField.statusSequence] = ExploreContract.schema(type: "integer")
            $0[LedgerField.revokedCredentialIDs] = ExploreContract.schema(type: "list")
            $0[LedgerField.credentials] = ExploreContract.schema(type: "list", description: "Every issued credential, signed, as JSON bytes.")
        }, requiredKeys: [
            LedgerField.policyJSON,
            LedgerField.journal,
            LedgerField.statusListJSON,
            LedgerField.credentials,
        ])
    }

    /// Everything the vault has signed and the policy it signs under. One
    /// snapshot, so the parts agree with each other.
    private func ledgerValue(_ binding: Binding) async throws -> ValueType {
        let vault = try await readyVault(binding)
        let snapshot = await vault.snapshot()
        let policy = snapshot.amendments.last?.policy ?? snapshot.initialPolicy
        guard let list = snapshot.statusList else {
            throw OrganizationVaultCellError.notReady(.statusListInvalid)
        }
        let revoked = Set(list.revokedCredentialIDs)

        var members = ValueTypeList()
        for member in policy.members {
            members.append(.object(GroupEntitySchema.object {
                $0["uuid"] = .string(member.identity.uuid)
                $0["displayName"] = member.identity.displayName.map(ValueType.string) ?? .null
                $0["roles"] = .list(member.roles.map { .string($0.rawValue) })
                $0["validFrom"] = .string(member.validFrom)
            }))
        }
        var journal = ValueTypeList()
        for entry in snapshot.journal {
            journal.append(.object(GroupEntitySchema.object {
                $0["sequence"] = .integer(entry.sequence)
                $0["recordedAt"] = .string(entry.recordedAt)
                $0["actionClass"] = .string(entry.actionClass)
                $0["proposalHash"] = .string(entry.proposalHash.base64EncodedString())
                $0["payloadHash"] = .string(entry.payloadHash.base64EncodedString())
                $0["payloadSummary"] = .string(entry.payloadSummary)
                $0["policyVersion"] = .integer(entry.policyVersion)
                $0["ruleID"] = .string(entry.ruleID)
                $0["approverUUIDs"] = .list(entry.approverUUIDs.map(ValueType.string))
            }))
        }
        var credentials = ValueTypeList()
        for credential in snapshot.issued {
            let credentialJSON = try Self.jsonData(credential)
            credentials.append(.object(GroupEntitySchema.object {
                $0[LedgerField.id] = .string(credential.id)
                $0[LedgerField.credentialJSON] = .data(credentialJSON)
                $0[LedgerField.revoked] = .bool(revoked.contains(credential.id))
            }))
        }
        let policyJSON = try Self.jsonData(policy)
        let policyHash = try policy.policyHash()
        let statusListJSON = try Self.jsonData(list)
        let freshness = await currentFreshness(of: list, now: try requireBound(binding).context.now)
        let freshnessJSON = try freshness.map { try Self.jsonData($0) }
        return .object(GroupEntitySchema.object {
            $0[LedgerField.policyJSON] = .data(policyJSON)
            $0[LedgerField.policyVersion] = .integer(policy.version)
            $0[LedgerField.policyHash] = .string(policyHash.base64EncodedString())
            $0[LedgerField.members] = .list(members)
            $0[LedgerField.journal] = .list(journal)
            $0[LedgerField.statusListJSON] = .data(statusListJSON)
            if let freshnessJSON {
                $0[LedgerField.statusFreshnessJSON] = .data(freshnessJSON)
            }
            $0[LedgerField.statusSequence] = .integer(list.sequence)
            $0[LedgerField.revokedCredentialIDs] = .list(list.revokedCredentialIDs.map(ValueType.string))
            $0[LedgerField.credentials] = .list(credentials)
        })
    }

    // MARK: propose

    private static var proposeInputSchema: ValueType {
        ExploreContract.objectSchema(properties: GroupEntitySchema.object {
            $0[ActionField.kind] = ExploreContract.schema(type: "string", description: "role.issue, role.revoke, policy.amend, membership.admit or membership.revoke.")
            $0[ActionField.proposer] = ExploreContract.schema(type: "data", description: "The proposer's public descriptor, as JSON bytes.")
            $0[ActionField.subject] = ExploreContract.schema(type: "data", description: "role.issue and membership.admit: the recipient's public descriptor, as JSON bytes.")
            $0[ActionField.role] = ExploreContract.schema(type: "string", description: "role.issue.")
            $0[ActionField.cohort] = ExploreContract.schema(type: "string", description: "role.issue, optional.")
            $0[ActionField.validUntil] = ExploreContract.schema(type: "string", description: "role.issue and membership.admit: ISO 8601.")
            $0[ActionField.credentialIDs] = ExploreContract.schema(type: "list", description: "role.revoke and membership.revoke.")
            $0[ActionField.policyJSON] = ExploreContract.schema(type: "data", description: "policy.amend: the next policy, as JSON bytes.")
        }, requiredKeys: [ActionField.kind, ActionField.proposer])
    }

    private static var proposeResultSchema: ValueType {
        ExploreContract.objectSchema(properties: GroupEntitySchema.object {
            $0[ActionField.proposalJSON] = ExploreContract.schema(type: "data", description: "The proposal to approve, as JSON bytes.")
            $0[ActionField.payloadJSON] = ExploreContract.schema(type: "data", description: "Exactly what the vault will sign, as JSON bytes.")
            $0[ActionField.summary] = ExploreContract.schema(type: "string", description: "What the approver is shown, derived from the payload.")
        }, requiredKeys: [ActionField.proposalJSON, ActionField.payloadJSON, ActionField.summary])
    }

    private static func descriptor(_ object: Object, _ field: String) throws -> IdentityPublicKeyDescriptor {
        guard case .data(let json)? = object[field] else {
            throw OrganizationVaultCellError.invalidPayload("\(field)_missing")
        }
        guard let descriptor = try? JSONDecoder().decode(IdentityPublicKeyDescriptor.self, from: json) else {
            throw OrganizationVaultCellError.invalidPayload("\(field)_undecodable")
        }
        return descriptor
    }

    private static func text(_ object: Object, _ field: String) throws -> String {
        guard case .string(let raw)? = object[field] else {
            throw OrganizationVaultCellError.invalidPayload("\(field)_missing")
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else {
            throw OrganizationVaultCellError.invalidPayload("\(field)_missing")
        }
        return trimmed
    }

    /// The credential ids of a revocation, none empty.
    private static func credentialIDs(_ object: Object) throws -> [String] {
        guard case .list(let values)? = object[ActionField.credentialIDs], values.isEmpty == false else {
            throw OrganizationVaultCellError.invalidPayload("credentialIDs_missing")
        }
        var ids: [String] = []
        for value in values {
            guard case .string(let id) = value, id.isEmpty == false else {
                throw OrganizationVaultCellError.invalidPayload("credentialIDs_invalid")
            }
            ids.append(id)
        }
        return ids
    }

    /// Builds the proposal and the payload it is a proposal for. The vault
    /// derives the summary from the payload; nothing is signed and nothing
    /// is stored.
    private func propose(_ payload: ValueType, _ found: Binding) async throws -> ValueType {
        guard isStopped(found) == false else {
            throw OrganizationVaultCellError.stopped
        }
        _ = try await readyVault(found)
        // `readyVault` may have waited for the gate. The table is read again
        // after it: a stop or a refusal that landed meanwhile is seen.
        let binding = await self.binding()
        guard isStopped(binding) == false else {
            throw OrganizationVaultCellError.stopped
        }
        let vault = try currentVault(binding)
        let bound = try requireBound(binding)
        guard case .object(let object) = payload else {
            throw OrganizationVaultCellError.invalidPayload("kind_missing")
        }
        let kind = try Self.text(object, ActionField.kind)
        let proposer = try Self.descriptor(object, ActionField.proposer)
        let now = bound.context.now

        let proposal: OrganizationActionProposal
        let payloadJSON: Data
        switch kind {
        case OrganizationActionClass.roleIssue:
            let subject = try Self.descriptor(object, ActionField.subject)
            let role = try Self.text(object, ActionField.role)
            let validUntil = try Self.text(object, ActionField.validUntil)
            guard GroupDefinition.date(validUntil) != nil else {
                throw OrganizationVaultCellError.invalidPayload("validUntil_invalid")
            }
            var cohort: String?
            switch object[ActionField.cohort] {
            case nil, .null?:
                cohort = nil
            case .string?:
                cohort = try Self.text(object, ActionField.cohort)
            default:
                throw OrganizationVaultCellError.invalidPayload("cohort_invalid")
            }
            let built = try await vault.proposeRole(
                subject: subject,
                role: role,
                cohort: cohort,
                validUntil: validUntil,
                proposer: proposer,
                now: now
            )
            proposal = built.proposal
            payloadJSON = try Self.jsonData(built.credential)
        case OrganizationActionClass.roleRevoke:
            let ids = try Self.credentialIDs(object)
            // A list that revokes nothing new would spend a sequence number
            // on no change.
            let alreadyRevoked = Set(await vault.statusList?.revokedCredentialIDs ?? [])
            guard ids.contains(where: { alreadyRevoked.contains($0) == false }) else {
                throw OrganizationVaultCellError.invalidPayload("nothing_to_revoke")
            }
            let built = try await vault.proposeRevocation(credentialIDs: ids, proposer: proposer, now: now)
            proposal = built.proposal
            payloadJSON = try Self.jsonData(built.list)
        case OrganizationActionClass.membershipAdmit:
            // A membership credential with the policy's member role, admitted
            // by a moderator (or the owners) who judged the request. The
            // role is the vault's to set: none is taken from the payload.
            let subject = try Self.descriptor(object, ActionField.subject)
            let validUntil = try Self.text(object, ActionField.validUntil)
            guard GroupDefinition.date(validUntil) != nil else {
                throw OrganizationVaultCellError.invalidPayload("validUntil_invalid")
            }
            let built = try await vault.proposeMembership(
                subject: subject,
                admittedVia: .moderator,
                validUntil: validUntil,
                proposer: proposer,
                now: now
            )
            proposal = built.proposal
            payloadJSON = try Self.jsonData(built.credential)
        case OrganizationActionClass.membershipRevoke:
            let ids = try Self.credentialIDs(object)
            let alreadyRevoked = Set(await vault.statusList?.revokedCredentialIDs ?? [])
            guard ids.contains(where: { alreadyRevoked.contains($0) == false }) else {
                throw OrganizationVaultCellError.invalidPayload("nothing_to_revoke")
            }
            // Membership credentials only: the vault refuses any other.
            let built = try await vault.proposeMembershipRevocation(credentialIDs: ids, proposer: proposer, now: now)
            proposal = built.proposal
            payloadJSON = try Self.jsonData(built.list)
        case OrganizationActionClass.policyAmend:
            guard case .data(let policyJSON)? = object[ActionField.policyJSON] else {
                throw OrganizationVaultCellError.invalidPayload("policyJSON_missing")
            }
            guard let next = try? JSONDecoder().decode(GovernancePolicy.self, from: policyJSON) else {
                throw OrganizationVaultCellError.invalidPayload("policyJSON_undecodable")
            }
            proposal = try await vault.proposeAmendment(next: next, proposer: proposer, now: now)
            payloadJSON = try Self.jsonData(next)
        default:
            throw OrganizationVaultCellError.invalidPayload("kind_unsupported")
        }

        let proposalJSON = try Self.jsonData(proposal)
        return .object(GroupEntitySchema.object {
            $0[ActionField.proposalJSON] = .data(proposalJSON)
            $0[ActionField.payloadJSON] = .data(payloadJSON)
            $0[ActionField.summary] = .string(proposal.payloadSummary)
        })
    }

    // MARK: sign

    // MARK: sign

    private static var signInputSchema: ValueType {
        ExploreContract.objectSchema(properties: GroupEntitySchema.object {
            $0[ActionField.bundleJSON] = ExploreContract.schema(type: "data", description: "The proposal with the owners' approvals, as JSON bytes.")
            $0[ActionField.payloadJSON] = ExploreContract.schema(type: "data", description: "The payload `propose` returned, unchanged.")
        }, requiredKeys: [ActionField.bundleJSON, ActionField.payloadJSON])
    }

    private static var signResultSchema: ValueType {
        ExploreContract.objectSchema(properties: GroupEntitySchema.object {
            $0[ActionField.resultJSON] = ExploreContract.schema(type: "data", description: "The signed credential, the signed status list or the adopted policy, as JSON bytes.")
            $0[ActionField.journalSequence] = ExploreContract.schema(type: "integer")
        }, requiredKeys: [ActionField.resultJSON, ActionField.journalSequence])
    }

    /// One signing call at a time. A second one is not queued: it is told to
    /// ask again, and has signed nothing.
    private func sign(_ payload: ValueType) async throws -> ValueType {
        let admitted = write { runtime -> Bool in
            guard runtime.signing == false else { return false }
            runtime.signing = true
            return true
        }
        guard admitted else {
            throw OrganizationVaultCellError.retry
        }
        do {
            let result = try await withGate { try await self.signInsideGate(payload) }
            write { $0.signing = false }
            return result
        } catch {
            write { $0.signing = false }
            throw error
        }
    }

    /// Hands the bundle and the payload to the vault, which decides. The cell
    /// adds no rule of its own to what binds the organization.
    ///
    /// The cell's group is read here, inside the gate, and not taken from
    /// the caller: a stop the node ledger took while this call waited for
    /// the gate is in the table by now, also when the cell's own record of
    /// it could not be written.
    private func signInsideGate(_ payload: ValueType) async throws -> ValueType {
        let binding = await self.binding()
        guard isStopped(binding) == false else {
            throw OrganizationVaultCellError.stopped
        }
        try await rebuildFromStorage(binding)
        guard isStopped(binding) == false else {
            throw OrganizationVaultCellError.stopped
        }
        let vault = try currentVault(binding)
        let bound = try requireBound(binding)
        guard case .object(let object) = payload,
              case .data(let bundleJSON)? = object[ActionField.bundleJSON] else {
            throw OrganizationVaultCellError.invalidPayload("bundleJSON_missing")
        }
        guard case .data(let payloadJSON)? = object[ActionField.payloadJSON] else {
            throw OrganizationVaultCellError.invalidPayload("payloadJSON_missing")
        }
        guard let bundle = try? JSONDecoder().decode(ApprovalBundle.self, from: bundleJSON) else {
            throw OrganizationVaultCellError.invalidPayload("bundleJSON_undecodable")
        }
        let now = bound.context.now
        let undecodable = OrganizationVaultCellError.invalidPayload("payloadJSON_undecodable")

        let resultJSON: Data
        do {
            switch bundle.proposal.actionClass {
            case OrganizationActionClass.roleIssue:
                guard let credential = try? JSONDecoder().decode(VCClaim.self, from: payloadJSON) else {
                    throw undecodable
                }
                let signed = try await vault.issueRole(credential: credential, bundle: bundle, now: now)
                resultJSON = try Self.jsonData(signed)
            case OrganizationActionClass.roleRevoke:
                guard let list = try? JSONDecoder().decode(OrganizationRoleStatusList.self, from: payloadJSON) else {
                    throw undecodable
                }
                let signed = try await vault.revoke(list: list, bundle: bundle, now: now)
                resultJSON = try Self.jsonData(signed)
                // The node mirrors the new list before the caller hears of
                // it, not at the next heartbeat.
                guard await offerStatusList(of: vault) else {
                    write { $0.phase = .refused(.statusListInvalid) }
                    throw OrganizationVaultCellError.notReady(.statusListInvalid)
                }
            case OrganizationActionClass.membershipAdmit:
                guard let credential = try? JSONDecoder().decode(VCClaim.self, from: payloadJSON) else {
                    throw undecodable
                }
                let signed = try await vault.admitMember(credential: credential, bundle: bundle, now: now)
                resultJSON = try Self.jsonData(signed)
            case OrganizationActionClass.membershipRevoke:
                guard let list = try? JSONDecoder().decode(OrganizationRoleStatusList.self, from: payloadJSON) else {
                    throw undecodable
                }
                let signed = try await vault.revokeMembership(list: list, bundle: bundle, now: now)
                resultJSON = try Self.jsonData(signed)
                guard await offerStatusList(of: vault) else {
                    write { $0.phase = .refused(.statusListInvalid) }
                    throw OrganizationVaultCellError.notReady(.statusListInvalid)
                }
            case OrganizationActionClass.policyAmend:
                guard let next = try? JSONDecoder().decode(GovernancePolicy.self, from: payloadJSON) else {
                    throw undecodable
                }
                try await vault.amend(to: next, bundle: bundle, now: now)
                resultJSON = try Self.jsonData(next)
            default:
                throw OrganizationVaultCellError.invalidPayload("actionClass_unsupported")
            }
        } catch OrganizationVaultError.signingInProgress {
            throw OrganizationVaultCellError.retry
        } catch OrganizationVaultError.stateNotStored {
            enterStoreFailed()
            throw OrganizationVaultCellError.persistenceUnavailable
        } catch OrganizationVaultCellError.persistenceUnavailable {
            enterStoreFailed()
            throw OrganizationVaultCellError.persistenceUnavailable
        }
        let journalSequence = await vault.journal.count
        return .object(GroupEntitySchema.object {
            $0[ActionField.resultJSON] = .data(resultJSON)
            $0[ActionField.journalSequence] = .integer(journalSequence)
        })
    }

    // MARK: operate

    private static var operateStateSchema: ValueType {
        ExploreContract.objectSchema(properties: GroupEntitySchema.object {
            $0[OperateField.phase] = ExploreContract.schema(type: "string")
            $0[OperateField.refusal] = GroupEntitySchema.nullable("string", description: "A fixed code, or null.")
            $0[OperateField.stopped] = ExploreContract.schema(type: "bool")
            $0[OperateField.stoppedAt] = GroupEntitySchema.nullable("string", description: "ISO 8601, or null.")
            $0[OperateField.recorded] = ExploreContract.schema(
                type: "bool", description: "Whether the node ledger holds the stop.")
            $0[OperateField.receiptID] = ExploreContract.schema(type: "string", description: "Only in the answer to operate.stop.")
            $0[OperateField.testHost] = ExploreContract.schema(type: "bool", description: "Present and true on a test host only.")
        }, requiredKeys: [
            OperateField.phase, OperateField.refusal, OperateField.stopped, OperateField.stoppedAt,
            OperateField.recorded,
        ])
    }

    /// Five fields. No owner names, no roles, no journal, no reason.
    private func operateStateValue(_ binding: Binding) -> ValueType {
        let phase = self.phase(binding)
        let cellStop = read { $0.committed.stop }
        let hostStop = binding.bound?.entry.state.stop
        let configuredStop = binding.bound?.entry.state.configuredStop
        var refusal = ValueType.null
        if case .refused(let code) = phase {
            refusal = .string(code.rawValue)
        }
        return .object(GroupEntitySchema.object {
            $0[OperateField.phase] = .string(phase.name)
            $0[OperateField.refusal] = refusal
            $0[OperateField.stopped] = .bool(cellStop != nil || hostStop != nil || configuredStop != nil)
            $0[OperateField.stoppedAt] = (cellStop?.at ?? hostStop?.at ?? configuredStop?.at).map(ValueType.string) ?? .null
            $0[OperateField.recorded] = .bool(hostStop != nil)
            if binding.context?.isTestHost == true {
                $0[OperateField.testHost] = .bool(true)
            }
        })
    }

    private func announce(topic: String, receiptID: String) {
        var element = FlowElement(
            title: topic,
            content: .object([OperateField.receiptID: .string(receiptID)]),
            properties: FlowElement.Properties(type: .event, contentType: .object)
        )
        element.topic = topic
        // Ids only: the reason stays in the stop record.
        read { $0.emit }?(element)
    }

    /// Stops the vault in whatever phase it is in.
    ///
    /// The node ledger is written first: once it holds the stop the vault is
    /// stopped, in this process and at every later start, whatever the cell's
    /// file says. The cell's own record is written after that, beside the
    /// snapshot bytes, which go back unchanged. A stop the ledger could not
    /// take is still written to the cell: stopping is never refused for want
    /// of a ledger. Such a stop holds, and the answer says `recorded: false`.
    ///
    /// Calling it again changes nothing that is in place: the first stop
    /// stands, and what is missing (the ledger's record or the cell's) is
    /// tried again.
    private func operateStop(_ payload: ValueType, requester: Identity, _ found: Binding) async throws -> ValueType {
        guard case .object(let object) = payload,
              case .string(let raw)? = object[OperateField.reason] else {
            throw OrganizationVaultCellError.invalidPayload("reason_missing")
        }
        let reason = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.stopReasonLength.contains(reason.count), GroupLedgerRecord.isReason(reason) else {
            throw OrganizationVaultCellError.invalidPayload("reason_length")
        }

        var binding = found
        var inLedger = binding.bound?.entry.state.stop != nil
        if inLedger == false, let bound = binding.bound, let recorder = bound.context.operatorRecords.current {
            let held = read { $0.committed.stop?.reason } ?? reason
            if (try? await recorder.recordStop(of: bound.entry.anchor, reason: held)) != nil {
                inLedger = true
                binding = await self.binding()
            }
        }

        var receiptID = read { $0.committed.stop?.receiptID }
        if receiptID == nil {
            do {
                // After a failed store, storage decides what the snapshot is.
                // The stop must not write older bytes over it.
                try await rebuildFromStorage(binding)
                if let existing = read({ $0.committed.stop }) {
                    receiptID = existing.receiptID
                } else {
                    let record = StopRecord(
                        receiptID: UUID().uuidString,
                        at: ISO8601DateFormatter().string(from: binding.context?.now ?? Date()),
                        byUUID: requester.uuid,
                        reason: reason
                    )
                    // Only the stop is new. The snapshot field goes back as
                    // it is held, also when it was found as something other
                    // than bytes.
                    var next = read { $0.committed }
                    next.stop = record
                    if next.groupAnchorID == nil {
                        next.groupAnchorID = read { $0.boundAnchorID }
                    }
                    try await persist(next)
                    receiptID = record.receiptID
                    announce(topic: Self.stoppedTopic, receiptID: record.receiptID)
                }
            } catch {
                // Not stopped anywhere: the caller is told the stop did not
                // take. Stopped in the ledger: it took, and the cell's own
                // record is written by a later call.
                guard inLedger else { throw error }
            }
        }
        guard case .object(var state) = operateStateValue(binding) else { return .null }
        if let receiptID {
            state[OperateField.receiptID] = .string(receiptID)
        }
        return .object(state)
    }

    /// Lifts a stop. The node ledger is written first: without a `resumed`
    /// record nothing is lifted, and a stop the ledger never held is not
    /// lifted at all. A stop the node's configuration holds is not lifted
    /// either: the ledger's stop and the cell's record go, and the answer
    /// still says `stopped: true`. Then the cell's own record is taken out of its file,
    /// and the vault goes through the whole start sequence again, from what
    /// storage holds, before it serves.
    private func operateResume(_ found: Binding) async throws -> ValueType {
        let bound = try requireBound(found)
        guard isStopped(found) else {
            return operateStateValue(found)
        }
        guard let recorder = bound.context.operatorRecords.current else {
            throw OrganizationVaultCellError.notReady(.ledgerUnavailable)
        }
        do {
            try await recorder.recordResume(of: bound.entry.anchor)
        } catch GroupOperatorRecordError.notStopped {
            throw OrganizationVaultCellError.stopNotRecorded
        } catch {
            throw OrganizationVaultCellError.notReady(.ledgerUnavailable)
        }
        let binding = await self.binding()

        // Nothing that was in memory while the vault was stopped serves
        // again, and nothing of it is written: the cell is read from
        // storage and the vault is built and verified from that, as at a
        // start. If storage does not answer, the cell's own stop record
        // stays and the vault stays stopped.
        if read({ $0.started }) {
            write {
                $0.phase = .storeFailed
                $0.vault = nil
            }
        }
        try await rebuildFromStorage(binding)
        if let lifted = read({ $0.committed.stop }) {
            var next = read { $0.committed }
            next.stop = nil
            try await persist(next)
            announce(topic: Self.resumedTopic, receiptID: lifted.receiptID)
        }
        return operateStateValue(binding)
    }
}
