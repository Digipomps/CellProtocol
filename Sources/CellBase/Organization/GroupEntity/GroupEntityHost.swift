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
    ///
    /// `genesisRecorded` says whether the node has recorded that the group
    /// was created (the node ledger's `active`). With true the genesis
    /// window is closed for the group, whatever its definition says: a cell
    /// file that has lost its snapshot is then missing storage, never a
    /// group to create again. The caller says which; there is no default.
    case restore(uuid: String, genesisRecorded: Bool)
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

/// What registering a group's group cell gave.
struct GroupCellRegistration {
    let entry: GroupTableEntry
    /// The group cell, bound to the group. nil when the plan was `none` or
    /// the group is refused.
    let cell: GroupEntityCell?
    let refusal: GroupEntityRefusal?
}

public final class GroupEntityHost: @unchecked Sendable {
    /// How often a ready vault cell offers its status list to the node again.
    public static let heartbeatInterval: TimeInterval = 300

    public let adapters: GroupHostAdapters

    let resolver: CellResolver
    let identityVault: IdentityVaultProtocol
    let nodeOwnerKey: IdentityPublicKeyDescriptor
    /// The node owner as the identity vault holds it: the identity that
    /// signs the node ledger and owns the directory cell.
    let nodeOwner: Identity
    let context: GroupHostContext

    let attachment: GroupHostAttachment
    private let lock = NSLock()
    /// Writes stops and resumes. The host's context holds it too, so it
    /// lives as long as the resolver's table does, also when the host object
    /// itself is let go.
    private let recorder: GroupHostOperatorRecorder
    /// Cell names this host has added a resolve for.
    private var resolvesAdded: Set<String> = []
    /// Registrations run one at a time.
    private let registrationGate = GroupMutationGate()
    /// Starts run one at a time, around the registrations they make.
    let startGate = GroupMutationGate()
    /// The node ledger once a start has opened it, and its cell.
    var openedLedger: (book: GroupLedgerBook, cell: GroupDirectoryCell)?
    /// Groups not listed as optional whose configured stop did not take.
    /// Each start that is given such a group again throws for it again.
    var configuredStopsNotTaken: Set<GroupAnchor> = []
    /// The single-use challenges of creations from a surface, by anchor.
    /// Memory only: after a restart the creator asks `create.prepare` again
    /// for the reservation the ledger still holds.
    var creationChallenges: [GroupAnchor: GroupCreationChallengeIssued] = [:]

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

    /// The test host. Package access: only targets of this package that
    /// take package access reach it, and `CellBaseTestSupport` is the one
    /// that names it. In this package only CellBase, CellBaseTestSupport
    /// and the test targets take package access, and the Linux gate checks
    /// the manifest for it, so no production target here can construct a
    /// host with a clock of its own, with or without an SPI import; nor can
    /// a module outside the package, except through the public
    /// `CellBaseTestSupport` product, which is test support and is never a
    /// production dependency. The clock is fixed here for the life of the
    /// host, every state the host's cells serve carries `testHost: true`,
    /// and a group that requires a non-exportable key is refused.
    package convenience init(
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
        let recorder = GroupHostOperatorRecorder(nodeOwnerKey: nodeOwnerKey, clock: clock)
        let records = GroupOperatorRecordsReference(recorder)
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
        self.nodeOwner = held
        self.adapters = adapters
        self.context = context
        self.recorder = recorder
        recorder.attach(to: resolver.groupTable, as: attachment)
    }

    func locked<T>(_ body: () throws -> T) rethrows -> T {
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
        recorder.useLedger(book)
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
    /// - Parameters:
    ///   - stop: The stop the node ledger holds for the group. The vault
    ///     then starts stopped, whatever its file says. A resume through the
    ///     operator contract lifts it.
    ///   - configuredStop: A stop the node's configuration holds for the
    ///     group. The vault is stopped for as long as this process runs: no
    ///     key of the cell lifts it, and a resume lifts the ledger's stop
    ///     only.
    func registerVault(
        _ definition: GroupDefinition,
        plan: GroupVaultCellPlan,
        stop: GroupTableStop? = nil,
        configuredStop: GroupTableStop? = nil
    ) async throws -> GroupVaultRegistration {
        await registrationGate.acquire()
        do {
            let result = try await registerVaultHoldingGate(
                definition, plan: plan, stop: stop, configuredStop: configuredStop)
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
        stop: GroupTableStop?,
        configuredStop: GroupTableStop?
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
        // A group the node has recorded as created is never created again:
        // once said, the window stays closed for the life of the table.
        var genesisRecorded = false
        if case .restore(_, true) = plan {
            genesisRecorded = true
        }
        var entry = try update(anchor) {
            if genesisRecorded {
                $0.genesisRecorded = true
            }
            if $0.genesisRecorded {
                $0.genesisOpenUntil = nil
            } else if case .pinned(let until?) = held.trust {
                $0.genesisOpenUntil = GroupDefinition.date(until)
            }
            if let stop, $0.stop == nil {
                $0.stop = stop
            }
            if let configuredStop, $0.configuredStop == nil {
                $0.configuredStop = configuredStop
            }
        }

        // Registered before with a cell: what was made then stands. The
        // name is not resolved here: resolving a name that has no live cell
        // builds one.
        if case .kept = registration, let bound = entry.state.vaultCellUUID {
            let live = await resolver.liveNamedCell(named: name)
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

        case .restore(let uuid, _):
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
            // The cell is read from this resolver's own storage, the one it
            // is written to. A storage that is the process default is not
            // asked. Until the restored cell is bound below it answers
            // `not_registered`.
            let refusal: GroupEntityRefusal
            switch await resolver.restorePersistedNamedScaffoldCellFromOwnStorage(
                uuid: uuid,
                named: name,
                as: OrganizationVaultCell.self,
                requester: owner,
                authorization: CellResolverRecoveryAuthorization()
            ) {
            case .restored(let restored):
                // What was restored is what was read above.
                if let cell = restored as? OrganizationVaultCell, cell.uuid == uuid,
                   (try? cell.persistedStateDigest()) == held {
                    do {
                        entry = try update(anchor) { $0.vaultCellUUID = uuid }
                    } catch {
                        await withdrawResolve(named: name)
                        return try refuse(anchor, .vaultBindingMismatch)
                    }
                    await cell.startIfBound()
                    return GroupVaultRegistration(entry: entry, cell: cell, refusal: nil)
                }
                refusal = .cellRestoreRejected
            case .missing:
                refusal = .storageMissing
            case .unavailable:
                refusal = .cellStorageUnavailable
            case .rejected(let reason):
                CellBase.diagnosticLog(
                    "GroupEntityHost: restoring the vault cell of \(anchor.id) was rejected: \(reason)",
                    domain: .lifecycle
                )
                refusal = .cellRestoreRejected
            }
            // A restore that did not give the group its cell leaves nothing
            // behind: no cell under the name, no resolve that would build
            // one, and no cell recorded for the group.
            await withdrawResolve(named: name)
            return try refuse(anchor, refusal)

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

    // MARK: Registering a group cell

    /// Restores or builds, by `plan`, the group cell of a group whose vault
    /// is registered, and binds it to the group. The rules are the vault's:
    /// identities are looked up and never created, a cell the caller names
    /// by UUID that storage does not hold refuses the group, and nothing is
    /// deleted or overwritten. `genesisRecorded` in a restore plan is the
    /// vault's to act on and is not read here.
    ///
    /// Throws `GroupEntityRefused(.notRegistered)` for a group whose vault
    /// has not been registered. A second call returns what the first made.
    func registerGroupCell(
        _ definition: GroupDefinition,
        plan: GroupVaultCellPlan
    ) async throws -> GroupCellRegistration {
        await registrationGate.acquire()
        do {
            let result = try await registerGroupCellHoldingGate(definition, plan: plan)
            await registrationGate.release()
            return result
        } catch {
            await registrationGate.release()
            throw error
        }
    }

    private func registerGroupCellHoldingGate(
        _ definition: GroupDefinition,
        plan: GroupVaultCellPlan
    ) async throws -> GroupCellRegistration {
        let anchor = definition.anchor
        let name = definition.names.group
        guard var entry = resolver.groupTable.entry(for: anchor) else {
            throw GroupEntityRefused(.notRegistered)
        }
        // The group registered first stands; another definition for its
        // anchor is not this group.
        guard let registered = try? entry.definition.definitionHash(),
              let offered = try? definition.definitionHash(), registered == offered else {
            throw GroupEntityRefused(.definitionConflict)
        }
        let owner = try await cellOwner(of: definition)

        if let bound = entry.state.groupCellUUID {
            let live = await resolver.liveNamedCell(named: name)
            guard let cell = live as? GroupEntityCell, cell.uuid == bound else {
                return GroupCellRegistration(entry: entry, cell: nil, refusal: entry.state.refusal ?? .groupBindingMismatch)
            }
            return GroupCellRegistration(entry: entry, cell: cell, refusal: entry.state.refusal)
        }
        let knownToResolver = await resolver.resolveOwnerPolicy(named: name) != nil
        if knownToResolver, locked({ resolvesAdded.contains(name) }) == false {
            throw GroupEntityRefused(.definitionConflict)
        }
        if let refusal = entry.state.refusal {
            return GroupCellRegistration(entry: entry, cell: nil, refusal: refusal)
        }

        func refused(_ code: GroupEntityRefusal) throws -> GroupCellRegistration {
            let held = try refuse(anchor, code)
            return GroupCellRegistration(entry: held.entry, cell: nil, refusal: held.refusal)
        }

        switch plan {
        case .none:
            return GroupCellRegistration(entry: entry, cell: nil, refusal: nil)

        case .restore(let uuid, _):
            do {
                try resolver.registerPersistedCellType(GroupEntityCell.self)
            } catch {
                return try refused(.cellStorageUnavailable)
            }
            let held: Data
            switch await resolver.loadTypedEmitCellResultFromOwnStorage(with: uuid) {
            case .loaded(let found):
                guard let stored = found as? GroupEntityCell, stored.uuid == uuid,
                      let digest = try? stored.persistedStateDigest() else {
                    return try refused(.cellRestoreRejected)
                }
                guard let storedOwner = try? IdentityLinkProtocolService.descriptor(for: stored.storedOwnerIdentity),
                      GroupKeyMaterial.same(storedOwner, definition.cellOwnerKey) else {
                    return try refused(.cellOwnerNotExpected)
                }
                held = digest
            case .missing:
                return try refused(.storageMissing)
            case .unavailable:
                return try refused(.cellStorageUnavailable)
            }
            try await addResolve(named: name, anchor: anchor, owner: owner, type: GroupEntityCell.self)
            let refusal: GroupEntityRefusal
            switch await resolver.restorePersistedNamedScaffoldCellFromOwnStorage(
                uuid: uuid,
                named: name,
                as: GroupEntityCell.self,
                requester: owner,
                authorization: CellResolverRecoveryAuthorization()
            ) {
            case .restored(let restored):
                if let cell = restored as? GroupEntityCell, cell.uuid == uuid,
                   (try? cell.persistedStateDigest()) == held {
                    do {
                        entry = try update(anchor) { $0.groupCellUUID = uuid }
                    } catch {
                        await withdrawResolve(named: name)
                        return try refused(.groupBindingMismatch)
                    }
                    await registerMembershipCell(definition, owner: owner)
                    return GroupCellRegistration(entry: self.entry(for: anchor) ?? entry, cell: cell, refusal: nil)
                }
                refusal = .cellRestoreRejected
            case .missing:
                refusal = .storageMissing
            case .unavailable:
                refusal = .cellStorageUnavailable
            case .rejected(let reason):
                CellBase.diagnosticLog(
                    "GroupEntityHost: restoring the group cell of \(anchor.id) was rejected: \(reason)",
                    domain: .lifecycle
                )
                refusal = .cellRestoreRejected
            }
            await withdrawResolve(named: name)
            return try refused(refusal)

        case .create:
            try await addResolve(named: name, anchor: anchor, owner: owner, type: GroupEntityCell.self)
            guard let made = try? await resolver.cellAtEndpoint(endpoint: Self.endpoint(name), requester: owner),
                  let cell = made as? GroupEntityCell else {
                return try refused(.cellStorageUnavailable)
            }
            do {
                try await resolver.persistCellSnapshotVerified(cell)
            } catch {
                return try refused(.cellStorageUnavailable)
            }
            do {
                entry = try update(anchor) { $0.groupCellUUID = cell.uuid }
            } catch {
                return try refused(.groupBindingMismatch)
            }
            await registerMembershipCell(definition, owner: owner)
            return GroupCellRegistration(entry: self.entry(for: anchor) ?? entry, cell: cell, refusal: nil)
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
        try await addResolve(named: name, anchor: anchor, owner: owner, type: OrganizationVaultCell.self)
    }

    func addResolve<T: Emit & OwnerInstantiable>(
        named name: String, anchor: GroupAnchor, owner: Identity, type: T.Type
    ) async throws {
        try await addResolve(named: name, identityDomain: anchor.ownerContext, owner: owner, type: type)
    }

    /// Adds a persistent, strict resolve for `name` with `owner` as its
    /// owner, once. A name the resolver already holds is a conflict.
    func addResolve<T: Emit & OwnerInstantiable>(
        named name: String, identityDomain: String, owner: Identity, type: T.Type,
        persistency: Persistancy = .persistant
    ) async throws {
        if locked({ resolvesAdded.contains(name) }) {
            return
        }
        do {
            try await resolver.addCellResolve(
                name: name,
                cellScope: .scaffoldUnique,
                persistency: persistency,
                identityDomain: identityDomain,
                owner: owner,
                ownerPolicy: .strict,
                type: type
            )
        } catch {
            throw GroupEntityRefused(.definitionConflict)
        }
        locked { _ = resolvesAdded.insert(name) }
    }

    /// Takes back the resolve this host added for `name`, with whatever cell
    /// is registered under it. Storage is not touched.
    func withdrawResolve(named name: String) async {
        guard locked({ resolvesAdded.remove(name) }) != nil else { return }
        await resolver.withdrawCellResolve(named: name)
    }

    @discardableResult
    func update(
        _ anchor: GroupAnchor, _ change: (inout GroupTableEntry.State) -> Void
    ) throws -> GroupTableEntry {
        do {
            return try resolver.groupTable.update(anchor, by: attachment, change)
        } catch let refusal as GroupTableRefusal {
            throw GroupEntityRefused(refusal.refusal)
        }
    }

    /// Whether this host added the resolve for `name`.
    func addedResolve(named name: String) -> Bool {
        locked { resolvesAdded.contains(name) }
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
    func recordStop(of anchor: GroupAnchor, reason: String) async throws {
        try await recorder.recordStop(of: anchor, reason: reason)
    }

    func recordResume(of anchor: GroupAnchor) async throws {
        try await recorder.recordResume(of: anchor)
    }

    func recordFounded(of anchor: GroupAnchor) async throws {
        try await recorder.recordFounded(of: anchor)
    }
}

/// Writes an operator's stop or resume to the node ledger and then to the
/// group's table entry.
///
/// It is not the host: the host's context holds it, and the context lives in
/// the resolver's table. A host object the application let go after start
/// therefore takes no recording with it. The table and the attachment are
/// held weakly; the table holds both for as long as it lives.
final class GroupHostOperatorRecorder: GroupOperatorRecording, @unchecked Sendable {
    private let nodeOwnerKey: IdentityPublicKeyDescriptor
    private let clock: @Sendable () -> Date
    private let lock = NSLock()
    private var ledgerBook: GroupLedgerBook?
    private weak var table: GroupResolverTable?
    private weak var attachment: GroupHostAttachment?

    init(nodeOwnerKey: IdentityPublicKeyDescriptor, clock: @escaping @Sendable () -> Date) {
        self.nodeOwnerKey = nodeOwnerKey
        self.clock = clock
    }

    func attach(to table: GroupResolverTable, as attachment: GroupHostAttachment) {
        lock.lock()
        defer { lock.unlock() }
        self.table = table
        self.attachment = attachment
    }

    func useLedger(_ book: GroupLedgerBook) {
        lock.lock()
        defer { lock.unlock() }
        ledgerBook = book
    }

    private var currentTable: GroupResolverTable? {
        lock.lock()
        defer { lock.unlock() }
        return table
    }

    private var book: GroupLedgerBook? {
        lock.lock()
        defer { lock.unlock() }
        return ledgerBook
    }

    private func update(_ anchor: GroupAnchor, _ change: (inout GroupTableEntry.State) -> Void) throws {
        lock.lock()
        let (table, attachment) = (self.table, self.attachment)
        lock.unlock()
        guard let table, let attachment else {
            throw GroupOperatorRecordError.ledgerUnavailable
        }
        try table.update(anchor, by: attachment, change)
    }

    /// The ledger first, the entry after: a stop the ledger does not hold is
    /// not shown as recorded.
    func recordStop(of anchor: GroupAnchor, reason: String) async throws {
        guard let book else {
            throw GroupOperatorRecordError.ledgerUnavailable
        }
        do {
            try await book.append(.stopped(anchor, reason: reason), actor: nodeOwnerKey, now: clock())
        } catch {
            // `alreadyStopped`: the ledger holds the stop already, which is
            // what was asked for. A failed write: the ledger the book read
            // back after it decides below.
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

    /// Appends the group's `active` record: its vault holds the sealed group
    /// now. From then on the genesis window is closed for the group, in the
    /// entry at once and at every later start. A group whose cells the
    /// ledger does not hold gets nothing appended.
    func recordFounded(of anchor: GroupAnchor) async throws {
        guard let book else {
            throw GroupOperatorRecordError.ledgerUnavailable
        }
        guard let definition = currentTable?.entry(for: anchor)?.definition else {
            throw GroupOperatorRecordError.ledgerUnavailable
        }
        if case .verified(let view) = await book.reading, let group = view.group(anchor) {
            if group.isActive == false {
                guard group.cells != nil else { throw GroupOperatorRecordError.ledgerUnavailable }
                do {
                    try await book.append(.active(definition), actor: nodeOwnerKey, now: clock())
                } catch {
                    // Held already, or a failed write the book read back
                    // after: the ledger decides.
                    guard case .verified(let after) = await book.reading,
                          after.group(anchor)?.isActive == true else {
                        throw GroupOperatorRecordError.ledgerUnavailable
                    }
                }
            }
        } else {
            throw GroupOperatorRecordError.ledgerUnavailable
        }
        try update(anchor) { $0.genesisRecorded = true }
    }

    /// Lifts the ledger's stop and nothing else. A stop the configuration
    /// holds is not the operator contract's to lift: it stays in the entry.
    func recordResume(of anchor: GroupAnchor) async throws {
        guard let book else {
            throw GroupOperatorRecordError.ledgerUnavailable
        }
        guard case .verified(let before) = await book.reading else {
            throw GroupOperatorRecordError.ledgerUnavailable
        }
        let wasStopped = before.group(anchor)?.stop != nil
        do {
            try await book.append(.resumed(anchor), actor: nodeOwnerKey, now: clock())
        } catch GroupLedgerError.refused(.notStopped) {
            throw GroupOperatorRecordError.notStopped
        } catch {
            // A failed write: the ledger the book read back after it
            // decides whether the resume is in it.
            guard wasStopped else { throw GroupOperatorRecordError.ledgerUnavailable }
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
