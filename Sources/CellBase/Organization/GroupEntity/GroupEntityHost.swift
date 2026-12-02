// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

// The one object a host makes per resolver to run group entities on it.
//
// This file holds the construction of a host and the part that registers a
// group's vault cell. A host attaches to its resolver's group table, once,
// and tells the table where owner keys are proven, who the operator is and
// what the time is. Cells read that through their own resolver; nothing here
// is a process static, so two resolvers in one process run two hosts that
// share nothing.
//
// Registering looks identities up and never creates one. It restores a cell
// the caller names by UUID or builds a new one on the caller's word, and it
// never deletes or overwrites a stored cell. A recorded cell that storage
// does not hold is a refusal, never a new cell.

/// Why a host could not be made.
public enum GroupEntityHostError: Error, Equatable, Sendable {
    /// The identity vault does not hold the node owner's key, or cannot sign
    /// with it.
    case nodeOwnerUnavailable
    /// The heartbeat interval or another construction value is not usable.
    case invalidConfiguration
}

/// What the host should do about a group's vault cell when it registers it.
enum GroupVaultCellPlan: Equatable, Sendable {
    /// The cell exists: restore exactly this one. If storage does not hold
    /// it the group is refused; nothing is built in its place.
    case restore(uuid: String)
    /// The cell has never existed on this node: build it.
    case create
    /// No cell is built or restored, and the vault's name gets no resolve.
    case none
}

/// What registering a group's vault gave.
struct GroupVaultRegistration {
    let entry: GroupTableEntry
    /// The vault cell, bound to the group. nil when the plan was `none` or
    /// the group is refused.
    let cell: OrganizationVaultCell?
    /// Why the group does not serve, when it does not. Also in the entry.
    let refusal: GroupEntityRefusal?
}

public final class GroupEntityHost: @unchecked Sendable {
    /// How often a ready vault cell offers its status list to the node again.
    public static let heartbeatInterval: TimeInterval = 300

    public let adapters: GroupHostAdapters

    let resolver: CellResolver
    let identityVault: IdentityVaultProtocol
    let nodeOwnerKey: IdentityPublicKeyDescriptor
    let context: GroupHostContext

    private let attachment: GroupHostAttachment
    private let lock = NSLock()
    private var ledgerBook: GroupLedgerBook?
    /// Cell names this host has added a resolve for.
    private var resolvesAdded: Set<String> = []
    /// Registrations run one at a time.
    private let registrationGate = GroupMutationGate()

    /// Attaches a host to `resolver`. A resolver takes one host in its life:
    /// a second throws `GroupEntityRefused(.hostAlreadyAttached)`.
    ///
    /// The clock is the system's and is not a parameter.
    ///
    /// - Parameters:
    ///   - identityVault: Holds the node owner's key and every group's cell
    ///     owner key. A reference type; nothing is ever created in it here.
    ///   - nodeOwner: The operator of every group on this resolver.
    public convenience init(
        resolver: CellResolver,
        identityVault: IdentityVaultProtocol,
        nodeOwner: Identity,
        adapters: GroupHostAdapters
    ) async throws {
        try await self.init(
            resolver: resolver, identityVault: identityVault, nodeOwner: nodeOwner, adapters: adapters,
            clock: { Date() }, heartbeatInterval: Self.heartbeatInterval, isTestHost: false)
    }

    /// The test host. Reached through `CellBaseTestSupport`, which is the
    /// only place that names this initialiser. The clock is fixed here for
    /// the life of the host, every state the host's cells serve carries
    /// `testHost: true`, and a group that requires a non-exportable key is
    /// refused.
    @_spi(GroupEntityTesting)
    public convenience init(
        testingResolver resolver: CellResolver,
        identityVault: IdentityVaultProtocol,
        nodeOwner: Identity,
        adapters: GroupHostAdapters,
        clock: @escaping @Sendable () -> Date,
        heartbeatInterval: TimeInterval
    ) async throws {
        try await self.init(
            resolver: resolver, identityVault: identityVault, nodeOwner: nodeOwner, adapters: adapters,
            clock: clock, heartbeatInterval: heartbeatInterval, isTestHost: true)
    }

    private init(
        resolver: CellResolver,
        identityVault: IdentityVaultProtocol,
        nodeOwner: Identity,
        adapters: GroupHostAdapters,
        clock: @escaping @Sendable () -> Date,
        heartbeatInterval: TimeInterval,
        isTestHost: Bool
    ) async throws {
        guard heartbeatInterval.isFinite, heartbeatInterval > 0 else {
            throw GroupEntityHostError.invalidConfiguration
        }
        // The node owner's key is taken from the identity vault, and must be
        // one the vault can sign with. Checked before the table is touched:
        // a host that cannot be made leaves the resolver free for one that
        // can.
        guard await identityVault.identityExistInVault(nodeOwner),
              let held = await identityVault.identity(forUUID: nodeOwner.uuid),
              held.uuid == nodeOwner.uuid,
              let fingerprint = nodeOwner.signingPublicKeyFingerprint,
              held.signingPublicKeyFingerprint == fingerprint,
              let signingVault = held.identityVault,
              (signingVault as AnyObject) === (identityVault as AnyObject),
              let nodeOwnerKey = try? IdentityLinkProtocolService.descriptor(for: held),
              await IdentitySigningChallenge.proveControl(
                of: held, domain: "GroupEntity", resource: "node-owner",
                action: "attach-host", audience: "GroupEntityHost") else {
            throw GroupEntityHostError.nodeOwnerUnavailable
        }
        let records = GroupOperatorRecordsReference()
        let context = GroupHostContext(
            identityVault: identityVault,
            nodeOwnerKey: nodeOwnerKey,
            clock: clock,
            heartbeatInterval: heartbeatInterval,
            isTestHost: isTestHost,
            operatorRecords: records)
        do {
            self.attachment = try resolver.groupTable.attachHost(context: context)
        } catch let refusal as GroupTableRefusal {
            throw GroupEntityRefused(refusal.refusal)
        }
        self.resolver = resolver
        self.identityVault = identityVault
        self.nodeOwnerKey = nodeOwnerKey
        self.adapters = adapters
        self.context = context
        records.set(self)
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    // MARK: Reading

    /// Every cell name a group of this host holds, registered or only
    /// recorded, folded as `GroupNames.folded` folds them.
    public var protectedCellNames: Set<String> {
        get async { resolver.groupTable.protectedCellNames }
    }

    func entry(for anchor: GroupAnchor) -> GroupTableEntry? {
        resolver.groupTable.entry(for: anchor)
    }

    // MARK: The ledger

    /// Gives the host the node ledger it writes stops and resumes to. Until
    /// then a stop holds in the cell only and a resume is refused.
    func useLedger(_ book: GroupLedgerBook) {
        locked { ledgerBook = book }
    }

    private var book: GroupLedgerBook? {
        locked { ledgerBook }
    }

    // MARK: Registering a vault

    /// Registers `definition` in the resolver's table and, by `plan`, restores
    /// or builds the group's vault cell and binds it to the group.
    ///
    /// Throws `GroupEntityRefused` for a fault in what the host was given: a
    /// cell owner or custodian identity that is missing or is another key, a
    /// definition that conflicts with a registered group, a cell name the
    /// resolver already knows as something else, and, on a test host, a group
    /// that requires a non-exportable key. Nothing is registered then.
    ///
    /// Storage that cannot be restored does not throw: the group is
    /// registered and refused, with the code in the entry and in the result.
    ///
    /// A second call with the same definition returns what the first made.
    ///
    /// - Parameter stop: A stop the node ledger or the configuration holds
    ///   for the group. The vault then starts stopped, whatever its file
    ///   says.
    func registerVault(
        _ definition: GroupDefinition,
        plan: GroupVaultCellPlan,
        stop: GroupTableStop? = nil
    ) async throws -> GroupVaultRegistration {
        await registrationGate.acquire()
        do {
            let result = try await registerVaultHoldingGate(definition, plan: plan, stop: stop)
            await registrationGate.release()
            return result
        } catch {
            await registrationGate.release()
            throw error
        }
    }

    private func registerVaultHoldingGate(
        _ definition: GroupDefinition,
        plan: GroupVaultCellPlan,
        stop: GroupTableStop?
    ) async throws -> GroupVaultRegistration {
        let table = resolver.groupTable
        let anchor = definition.anchor
        let name = definition.names.vault

        if context.isTestHost, definition.keyCustody == .nonExportableRequired {
            throw GroupEntityRefused(.softwareKeyNotAllowed)
        }
        // The identities. Looked up, never created.
        let owner = try await cellOwner(of: definition)
        _ = try await adapters.custody.verifiedCustodian(for: definition)

        // A name the resolver knows that this host did not put there is
        // somebody else's cell.
        let knownToResolver = await resolver.resolveOwnerPolicy(named: name) != nil
        let addedHere = locked { resolvesAdded.contains(name) }
        if knownToResolver, addedHere == false {
            throw GroupEntityRefused(.definitionConflict)
        }

        let registration: GroupTableRegistration
        do {
            registration = try table.register(definition, adapters: adapters, by: attachment)
        } catch let refusal as GroupTableRefusal {
            throw GroupEntityRefused(refusal.refusal)
        }
        // What was registered first stands, its trust anchor included.
        let held = registration.entry.definition
        var entry = try update(anchor) {
            if case .pinned(let until?) = held.trust {
                $0.genesisOpenUntil = GroupDefinition.date(until)
            }
            if let stop, $0.stop == nil {
                $0.stop = stop
            }
        }

        // Registered before with a cell: what was made then stands.
        if case .kept = registration, let bound = entry.state.vaultCellUUID {
            let live = try? await resolver.cellAtEndpoint(endpoint: Self.endpoint(name), requester: owner)
            guard let cell = live as? OrganizationVaultCell, cell.uuid == bound else {
                return GroupVaultRegistration(entry: entry, cell: nil, refusal: entry.state.refusal ?? .vaultBindingMismatch)
            }
            return GroupVaultRegistration(entry: entry, cell: cell, refusal: entry.state.refusal)
        }
        if let refusal = entry.state.refusal {
            return GroupVaultRegistration(entry: entry, cell: nil, refusal: refusal)
        }

        switch plan {
        case .none:
            return GroupVaultRegistration(entry: entry, cell: nil, refusal: nil)

        case .restore(let uuid):
            // Storage is asked before the name gets a resolve: a name with a
            // resolve and no cell would be given a new, empty cell by the
            // first caller that resolves it.
            // A resolver that has never held a vault cell cannot read one
            // until it knows the type.
            do {
                try resolver.registerPersistedCellType(OrganizationVaultCell.self)
            } catch {
                return try refuse(anchor, .cellStorageUnavailable)
            }
            let held: Data
            switch await resolver.loadTypedEmitCellResultFromOwnStorage(with: uuid) {
            case .loaded(let found):
                guard let stored = found as? OrganizationVaultCell, stored.uuid == uuid,
                      let digest = try? stored.persistedStateDigest() else {
                    return try refuse(anchor, .cellRestoreRejected)
                }
                // Another owner's cell file is not this group's vault,
                // whatever UUID the host was told.
                guard let storedOwner = try? IdentityLinkProtocolService.descriptor(for: stored.storedOwnerIdentity),
                      GroupKeyMaterial.same(storedOwner, definition.cellOwnerKey) else {
                    return try refuse(anchor, .cellOwnerNotExpected)
                }
                held = digest
            case .missing:
                return try refuse(anchor, .storageMissing)
            case .unavailable:
                return try refuse(anchor, .cellStorageUnavailable)
            }
            try await addResolve(named: name, anchor: anchor, owner: owner)
            // Bound before it loads, so the restored cell finds its group at
            // its first start.
            do {
                entry = try update(anchor) { $0.vaultCellUUID = uuid }
            } catch {
                return try refuse(anchor, .vaultBindingMismatch)
            }
            switch await resolver.restorePersistedNamedScaffoldCell(
                uuid: uuid,
                named: name,
                as: OrganizationVaultCell.self,
                requester: owner,
                authorization: CellResolverRecoveryAuthorization()
            ) {
            case .restored(let restored):
                // The cell that was restored is the one this resolver's own
                // storage holds: a process-wide storage that answers with
                // another file for the same UUID is not let in.
                guard let cell = restored as? OrganizationVaultCell, cell.uuid == uuid,
                      (try? cell.persistedStateDigest()) == held else {
                    return try refuse(anchor, .cellRestoreRejected)
                }
                await cell.startIfBound()
                return GroupVaultRegistration(entry: entry, cell: cell, refusal: nil)
            case .missing:
                return try refuse(anchor, .storageMissing)
            case .unavailable:
                return try refuse(anchor, .cellStorageUnavailable)
            case .rejected(let reason):
                CellBase.diagnosticLog(
                    "GroupEntityHost: restoring the vault cell of \(anchor.id) was rejected: \(reason)",
                    domain: .lifecycle
                )
                return try refuse(anchor, .cellRestoreRejected)
            }

        case .create:
            let cell: OrganizationVaultCell
            do {
                cell = try await createVaultCell(for: definition, owner: owner)
            } catch let refused as GroupEntityRefused {
                return try refuse(anchor, refused.code)
            }
            do {
                entry = try bindVaultCell(uuid: cell.uuid, to: anchor)
            } catch {
                return try refuse(anchor, .vaultBindingMismatch)
            }
            await cell.startIfBound()
            return GroupVaultRegistration(entry: entry, cell: cell, refusal: nil)
        }
    }

    /// Builds the vault cell of a registered group and stores it, verified.
    /// The cell is not bound yet: until `bindVaultCell(uuid:to:)` it answers
    /// `not_registered` and serves nothing. A caller that records the cell
    /// somewhere first (the node ledger) does so between the two.
    func createVaultCell(for definition: GroupDefinition, owner: Identity) async throws -> OrganizationVaultCell {
        let name = definition.names.vault
        try await addResolve(named: name, anchor: definition.anchor, owner: owner)
        guard let made = try? await resolver.cellAtEndpoint(endpoint: Self.endpoint(name), requester: owner),
              let cell = made as? OrganizationVaultCell else {
            throw GroupEntityRefused(.cellStorageUnavailable)
        }
        // A cell whose file is not known to be on disk is never bound: a
        // restart would find a recorded cell and no file.
        do {
            try await resolver.persistCellSnapshotVerified(cell)
        } catch {
            throw GroupEntityRefused(.cellStorageUnavailable)
        }
        return cell
    }

    /// Makes `uuid` the vault cell of the group. A group's vault cell, once
    /// set, stays.
    @discardableResult
    func bindVaultCell(uuid: String, to anchor: GroupAnchor) throws -> GroupTableEntry {
        try update(anchor) { $0.vaultCellUUID = uuid }
    }

    /// The identity the host's vault holds at the group's owner context, when
    /// it is the key the definition names and the vault can sign with it.
    func cellOwner(of definition: GroupDefinition) async throws -> Identity {
        let context = definition.anchor.ownerContext
        guard let identity = await identityVault.identity(for: context, makeNewIfNotFound: false),
              let held = try? IdentityLinkProtocolService.descriptor(for: identity) else {
            throw GroupEntityRefused(.cellOwnerUnavailable)
        }
        guard GroupKeyMaterial.same(held, definition.cellOwnerKey) else {
            throw GroupEntityRefused(.cellOwnerNotExpected)
        }
        guard let signingVault = identity.identityVault,
              (signingVault as AnyObject) === (identityVault as AnyObject),
              await IdentitySigningChallenge.proveControl(
                of: identity, domain: "GroupEntity", resource: context,
                action: "cell-owner", audience: "GroupEntityHost") else {
            throw GroupEntityRefused(.cellOwnerUnavailable)
        }
        return identity
    }

    private func addResolve(named name: String, anchor: GroupAnchor, owner: Identity) async throws {
        if locked({ resolvesAdded.contains(name) }) {
            return
        }
        do {
            try await resolver.addCellResolve(
                name: name,
                cellScope: .scaffoldUnique,
                persistency: .persistant,
                identityDomain: anchor.ownerContext,
                owner: owner,
                ownerPolicy: .strict,
                type: OrganizationVaultCell.self
            )
        } catch {
            throw GroupEntityRefused(.definitionConflict)
        }
        locked { _ = resolvesAdded.insert(name) }
    }

    @discardableResult
    private func update(
        _ anchor: GroupAnchor, _ change: (inout GroupTableEntry.State) -> Void
    ) throws -> GroupTableEntry {
        do {
            return try resolver.groupTable.update(anchor, by: attachment, change)
        } catch let refusal as GroupTableRefusal {
            throw GroupEntityRefused(refusal.refusal)
        }
    }

    /// Holds a refusal against one group. The first refusal stays.
    @discardableResult
    func refuse(_ anchor: GroupAnchor, _ refusal: GroupEntityRefusal) throws -> GroupVaultRegistration {
        CellBase.diagnosticLog(
            "ERROR GroupEntityHost: \(anchor.id) is refused: \(refusal.rawValue)",
            domain: .lifecycle
        )
        let entry = try update(anchor) {
            if $0.refusal == nil {
                $0.refusal = refusal
            }
        }
        return GroupVaultRegistration(entry: entry, cell: nil, refusal: entry.state.refusal)
    }

    static func endpoint(_ cellName: String) -> String {
        "cell:///\(cellName)"
    }
}

// MARK: - Stops and resumes

extension GroupEntityHost: GroupOperatorRecording {
    /// The ledger first, the entry after: a stop the ledger does not hold is
    /// not shown as recorded.
    func recordStop(of anchor: GroupAnchor, reason: String) async throws {
        guard let book else {
            throw GroupOperatorRecordError.ledgerUnavailable
        }
        let now = context.now
        do {
            try await book.append(.stopped(anchor, reason: reason), actor: nodeOwnerKey, now: now)
        } catch GroupLedgerError.refused(.alreadyStopped) {
            // The ledger holds the stop already. That is what was asked for.
        } catch {
            throw GroupOperatorRecordError.ledgerUnavailable
        }
        guard case .verified(let view) = await book.reading, let held = view.group(anchor)?.stop else {
            throw GroupOperatorRecordError.ledgerUnavailable
        }
        _ = try? update(anchor) {
            if $0.stop == nil {
                $0.stop = GroupTableStop(reason: held.reason, at: held.at)
            }
        }
    }

    func recordResume(of anchor: GroupAnchor) async throws {
        guard let book else {
            throw GroupOperatorRecordError.ledgerUnavailable
        }
        do {
            try await book.append(.resumed(anchor), actor: nodeOwnerKey, now: context.now)
        } catch GroupLedgerError.refused(.notStopped) {
            throw GroupOperatorRecordError.notStopped
        } catch {
            throw GroupOperatorRecordError.ledgerUnavailable
        }
        guard case .verified(let view) = await book.reading, view.group(anchor)?.stop == nil else {
            throw GroupOperatorRecordError.ledgerUnavailable
        }
        do {
            try update(anchor) { $0.stop = nil }
        } catch {
            throw GroupOperatorRecordError.ledgerUnavailable
        }
    }
}
