// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

// Starting the groups of one host: definitions in, one report out.
//
// The order is fixed. Everything that is the host's configuration is checked
// first, and a fault there throws before any group is registered: two
// definitions that may not share a node, a group identity that is missing or
// is another key, a cell name the resolver holds for something else, a stop
// for an anchor nobody runs. Then the node ledger is opened and verified
// against the node owner's key from the identity vault, and the node's
// status marks are loaded. Only then does any cell exist.
//
// From there each group goes on its own. Storage that cannot be restored,
// a ledger that cannot be read, a cell file that is gone: each refuses the
// group it belongs to, with a fixed code, and the next group starts as if
// nothing happened. Nothing is created that the ledger does not allow, no
// identity is made, and nothing stored is deleted or overwritten.

/// What a start is told besides the definitions.
public struct GroupStartOptions: Equatable, Sendable {
    /// Groups that may fail on a configuration fault without failing the
    /// start: such a group is refused in the report instead.
    public var optional: Set<GroupAnchor>
    /// Stops the node's configuration holds, with their reasons. Applied
    /// before any cell of the group serves, at every start while configured.
    /// No key of any cell lifts one; only a start without it does.
    public var configStops: [GroupAnchor: String]

    public init(optional: Set<GroupAnchor> = [], configStops: [GroupAnchor: String] = [:]) {
        self.optional = optional
        self.configStops = configStops
    }
}

/// How one group stands.
public enum GroupStatus: Equatable, Sendable {
    case ready
    /// The group may be founded now: its genesis window is open and its
    /// vault holds nothing.
    case awaitingGenesis
    case stopped
    case refused(GroupEntityRefusal)
}

/// A configuration fault. A start that throws one has registered no group
/// of this start that was not registered before.
public enum GroupStartError: Error, Equatable, Sendable {
    /// A group not listed as optional cannot run: a missing identity, a key
    /// that is not the definition's, a custody that does not hold the key,
    /// a cell name taken by something else, or another definition registered
    /// under the anchor.
    case group(GroupAnchor, GroupEntityRefusal)
    /// Two definitions offered to one start may not be on one node together,
    /// or one anchor is offered with two definitions.
    case definitionsConflict(GroupAnchor, GroupAnchor)
    /// A configured stop names an anchor this host runs no group for.
    case unknownStopAnchor(String)
    /// A configured stop's reason is shorter or longer than a stop record
    /// takes, or holds characters it does not take.
    case stopReasonInvalid(GroupAnchor)
    /// A configured stop did not take on a group that is not refused.
    case stopNotTaken(GroupAnchor)
    /// The process's status registry saves its marks to another node anchor
    /// store than this host's.
    case statusRegistryBoundElsewhere
}

/// What a start found, one line per group.
public struct GroupRegistrationReport: Equatable, Sendable {
    public struct Group: Equatable, Sendable {
        public let anchor: GroupAnchor
        public let status: GroupStatus
        public let trustTier: GroupTrustTier
        /// The cells the group runs on, when it has them.
        public let groupCellUUID: String?
        public let vaultCellUUID: String?
        /// True when the node's configuration holds a stop for the group.
        public let configuredStop: Bool
    }

    /// In the order the definitions were given, then the groups only the
    /// node ledger holds.
    public let groups: [Group]
    /// Why the node ledger could not be used, or nil when it verified.
    public let ledgerRefusal: GroupEntityRefusal?

    public func group(_ anchor: GroupAnchor) -> Group? {
        groups.first { $0.anchor == anchor }
    }

    public func status(of anchor: GroupAnchor) -> GroupStatus? {
        group(anchor)?.status
    }
}

/// Holds the directory cell for the ledger book's store, which must be
/// `Sendable`. Weak: the resolver holds the cell.
private final class GroupDirectoryCellReference: @unchecked Sendable {
    weak var cell: GroupDirectoryCell?

    init(_ cell: GroupDirectoryCell) {
        self.cell = cell
    }
}

/// The node owner, for the ledger book's signer.
private final class GroupNodeSigner: @unchecked Sendable {
    let identity: Identity

    init(_ identity: Identity) {
        self.identity = identity
    }

    func sign(_ data: Data) async throws -> Data {
        guard let signature = try await identity.sign(data: data), signature.isEmpty == false else {
            throw GroupLedgerError.signatureRefused
        }
        return signature
    }
}

extension GroupEntityHost {
    // MARK: Start

    /// Registers and starts `declared`, and every group the node ledger
    /// holds a declaration for, and says how each one stands.
    ///
    /// Idempotent for equal definitions: a second start in the same process
    /// returns the same cells and changes nothing.
    ///
    /// Throws `GroupStartError` for a fault in the configuration (see there)
    /// on a group not listed as optional. Storage and the ledger never
    /// throw: a group whose storage or ledger cannot be relied on is refused
    /// in the report, and every other group starts.
    public func start(
        declared: [GroupDefinition], options: GroupStartOptions = GroupStartOptions()
    ) async throws -> GroupRegistrationReport {
        await startGate.acquire()
        do {
            let report = try await startHoldingGate(declared: declared, options: options)
            await startGate.release()
            return report
        } catch {
            await startGate.release()
            throw error
        }
    }

    private func startHoldingGate(
        declared: [GroupDefinition], options: GroupStartOptions
    ) async throws -> GroupRegistrationReport {
        // 1. The definitions, among themselves.
        var definitions: [GroupDefinition] = []
        for definition in declared {
            if let held = definitions.first(where: { $0.anchor == definition.anchor }) {
                guard (try? held.definitionHash()) == (try? definition.definitionHash()),
                      held.trust == definition.trust else {
                    throw GroupStartError.definitionsConflict(held.anchor, definition.anchor)
                }
                continue
            }
            definitions.append(definition)
        }
        if let conflict = GroupDefinition.firstConflict(in: definitions) {
            throw GroupStartError.definitionsConflict(conflict.first, conflict.second)
        }

        // 2. Each group's configuration, before anything is registered.
        var refusedEarly: [GroupAnchor: GroupEntityRefusal] = [:]
        for definition in definitions {
            if let code = await configurationFault(of: definition) {
                guard options.optional.contains(definition.anchor) else {
                    throw GroupStartError.group(definition.anchor, code)
                }
                refusedEarly[definition.anchor] = code
            }
        }
        var configuredStops: [GroupAnchor: GroupTableStop] = [:]
        let stoppedAt = ISO8601DateFormatter().string(from: context.now)
        for (anchor, raw) in options.configStops {
            let reason = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard GroupLedgerRecord.reasonLengths.contains(reason.count), GroupLedgerRecord.isReason(reason) else {
                throw GroupStartError.stopReasonInvalid(anchor)
            }
            configuredStops[anchor] = GroupTableStop(reason: reason, at: stoppedAt)
        }

        // 3. The node ledger, then the node's status marks. Both before any
        // cell exists.
        let reading = await openNodeLedger()
        var ledgerRefusal = reading.refusal
        do {
            try await GroupStatusHighWaterMarks.bind(CredentialStatusRegistry.shared, to: adapters.nodeAnchor)
        } catch GroupNodeAnchorStoreError.registryBoundToAnotherStore {
            throw GroupStartError.statusRegistryBoundElsewhere
        } catch {
            // Marks that were not loaded would let an older status list in.
            ledgerRefusal = ledgerRefusal ?? .ledgerUnavailable
        }

        // 4. What the ledger holds: every name it ever recorded is protected,
        // and every group declared in it and not in the files runs too.
        var ledgerDefinitions: [GroupDefinition] = []
        if case .verified(let view) = reading {
            let offered = Set(definitions.map(\.anchor))
            for group in view.groups {
                guard let declaration = group.declaration, let definition = declaration.definition else { continue }
                let retiring = group.isAbandoned && offered.contains(group.anchor) == false
                    && resolver.groupTable.entry(for: group.anchor) == nil
                try? resolver.groupTable.protect(
                    definition.names, for: group.anchor, retiring: retiring, by: attachment)
                if declaration.kind == .declared, group.isAbandoned == false,
                   offered.contains(group.anchor) == false {
                    ledgerDefinitions.append(definition)
                }
            }
        }
        let known = Set((definitions + ledgerDefinitions).map(\.anchor))
        for anchor in configuredStops.keys where known.contains(anchor) == false {
            throw GroupStartError.unknownStopAnchor(anchor.id)
        }

        // 5. Each group on its own.
        var lines: [GroupRegistrationReport.Group] = []
        for definition in definitions + ledgerDefinitions {
            let anchor = definition.anchor
            let tier = adapters.ledgerAnchoring.tier(for: definition.trust)
            if let code = refusedEarly[anchor] {
                lines.append(GroupRegistrationReport.Group(
                    anchor: anchor, status: .refused(code), trustTier: tier,
                    groupCellUUID: nil, vaultCellUUID: nil, configuredStop: configuredStops[anchor] != nil))
                continue
            }
            let fromFiles = definitions.contains { $0.anchor == anchor }
            do {
                try await startGroup(
                    definition, reading: reading, ledgerRefusal: ledgerRefusal,
                    configuredStop: configuredStops[anchor])
            } catch let refused as GroupEntityRefused {
                if fromFiles, options.optional.contains(anchor) == false, entry(for: anchor) == nil {
                    throw GroupStartError.group(anchor, refused.code)
                }
                if entry(for: anchor) != nil {
                    _ = try? refuse(anchor, refused.code)
                } else {
                    lines.append(GroupRegistrationReport.Group(
                        anchor: anchor, status: .refused(refused.code), trustTier: tier,
                        groupCellUUID: nil, vaultCellUUID: nil, configuredStop: configuredStops[anchor] != nil))
                    continue
                }
            }
            let entry = self.entry(for: anchor)
            if configuredStops[anchor] != nil, entry?.state.configuredStop == nil, entry?.state.refusal == nil {
                throw GroupStartError.stopNotTaken(anchor)
            }
            let status = await self.status(of: anchor) ?? .refused(.notRegistered)
            lines.append(GroupRegistrationReport.Group(
                anchor: anchor, status: status, trustTier: tier,
                groupCellUUID: entry?.state.groupCellUUID, vaultCellUUID: entry?.state.vaultCellUUID,
                configuredStop: entry?.state.configuredStop != nil))
        }
        return GroupRegistrationReport(groups: lines, ledgerRefusal: ledgerRefusal)
    }

    /// What in the host's configuration keeps `definition` from running, or
    /// nil. Looks identities up and never creates one; touches nothing.
    private func configurationFault(of definition: GroupDefinition) async -> GroupEntityRefusal? {
        if context.isTestHost, definition.keyCustody == .nonExportableRequired {
            return .softwareKeyNotAllowed
        }
        if let held = entry(for: definition.anchor),
           (try? held.definition.definitionHash()) != (try? definition.definitionHash()) {
            return .definitionConflict
        }
        for name in [definition.names.group, definition.names.vault] {
            if await resolver.resolveOwnerPolicy(named: name) != nil, addedResolve(named: name) == false {
                return .definitionConflict
            }
        }
        do {
            _ = try await cellOwner(of: definition)
            _ = try await adapters.custody.verifiedCustodian(for: definition)
        } catch let refused as GroupEntityRefused {
            return refused.code
        } catch {
            return .custodianUnavailable
        }
        return nil
    }

    /// Registers one group and restores or founds its cells, as the ledger
    /// says. Throws `GroupEntityRefused` only for what `configurationFault`
    /// checks; everything else is held as the group's refusal.
    private func startGroup(
        _ definition: GroupDefinition,
        reading: GroupLedgerReading,
        ledgerRefusal: GroupEntityRefusal?,
        configuredStop: GroupTableStop?
    ) async throws {
        let anchor = definition.anchor
        let plan: GroupStartPlan
        if let ledgerRefusal {
            plan = GroupStartPlan(step: .refuse(ledgerRefusal))
        } else {
            plan = GroupStartPlan(definition: definition, ledger: reading, now: context.now)
        }
        let ledgerStop = plan.stop.map { GroupTableStop(reason: $0.reason, at: $0.at) }

        // The group is registered with its stops and no cell first, so a stop
        // is in place before either cell can serve.
        let first = try await registerVault(definition, plan: .none, stop: ledgerStop, configuredStop: configuredStop)
        if first.refusal != nil || first.entry.state.vaultCellUUID != nil {
            // Refused already, or running from an earlier start.
            return
        }

        switch plan.step {
        case .refuse(let code):
            try refuse(anchor, code)

        case .notFounded:
            break

        case .restore(let groupCellUUID, let vaultCellUUID):
            var isActive = false
            if case .verified(let view) = reading {
                isActive = view.group(anchor)?.isActive ?? false
            }
            // The group cell first: a founder reads through it why the group
            // is refused when the vault is the cell that cannot be restored.
            let group = try await registerGroupCell(
                definition, plan: .restore(uuid: groupCellUUID, genesisRecorded: isActive))
            guard group.refusal == nil else { return }
            let vault = try await registerVault(
                definition, plan: .restore(uuid: vaultCellUUID, genesisRecorded: isActive),
                stop: ledgerStop, configuredStop: configuredStop)
            guard let cell = vault.cell, vault.refusal == nil else { return }
            // Founded before the last stop of the process, and not recorded
            // as founded: the sealed vault in storage says it was.
            if isActive == false, await cell.currentPhase() == .ready {
                try? await recordFounded(of: anchor)
            }

        case .genesis:
            try await foundCells(definition)
        }
    }

    /// Builds both cells of a group the ledger lets be founded, records them
    /// in the ledger, and only then lets them serve. Either cell's file is
    /// stored and read back before the record is written; a record is never
    /// written for a cell storage does not hold.
    private func foundCells(_ definition: GroupDefinition) async throws {
        let anchor = definition.anchor
        let owner = try await cellOwner(of: definition)
        guard let book = openedLedger?.book else {
            try refuse(anchor, .ledgerUnavailable)
            return
        }
        let vault: OrganizationVaultCell
        let group: GroupEntityCell
        do {
            vault = try await createVaultCell(for: definition, owner: owner)
            group = try await createGroupCell(for: definition, owner: owner)
        } catch let refused as GroupEntityRefused {
            await withdrawResolve(named: definition.names.vault)
            await withdrawResolve(named: definition.names.group)
            try refuse(anchor, refused.code)
            return
        }
        do {
            try await book.append(
                .cells(of: definition, groupCellUUID: group.uuid, vaultCellUUID: vault.uuid),
                actor: nodeOwnerKey, now: context.now)
        } catch {
            // Not recorded, or not known to be. The two files stay where they
            // are and are never served under these names in this process.
            await withdrawResolve(named: definition.names.vault)
            await withdrawResolve(named: definition.names.group)
            try refuse(anchor, .ledgerUnavailable)
            return
        }
        do {
            try update(anchor) {
                $0.groupCellUUID = group.uuid
                $0.vaultCellUUID = vault.uuid
            }
        } catch {
            try refuse(anchor, .vaultBindingMismatch)
            return
        }
        await vault.startIfBound()
    }

    /// Builds the group cell of a registered group and stores it, verified,
    /// without binding it: until the host records it, it answers
    /// `not_registered`.
    func createGroupCell(for definition: GroupDefinition, owner: Identity) async throws -> GroupEntityCell {
        let name = definition.names.group
        try await addResolve(named: name, anchor: definition.anchor, owner: owner, type: GroupEntityCell.self)
        guard let made = try? await resolver.cellAtEndpoint(endpoint: Self.endpoint(name), requester: owner),
              let cell = made as? GroupEntityCell else {
            throw GroupEntityRefused(.cellStorageUnavailable)
        }
        do {
            try await resolver.persistCellSnapshotVerified(cell)
        } catch {
            throw GroupEntityRefused(.cellStorageUnavailable)
        }
        return cell
    }

    // MARK: Status

    /// How the group stands now, or nil when this host has not registered it.
    public func status(of anchor: GroupAnchor) async -> GroupStatus? {
        guard let entry = entry(for: anchor) else { return nil }
        if let refusal = entry.state.refusal {
            return .refused(refusal)
        }
        let stoppedByHost = entry.state.stop != nil || entry.state.configuredStop != nil
        guard let vaultUUID = entry.state.vaultCellUUID else {
            // No cells: never founded on this node, and not to be founded now.
            return stoppedByHost ? .stopped : .refused(.snapshotMissing)
        }
        guard let cell = await resolver.liveNamedCell(named: entry.definition.names.vault) as? OrganizationVaultCell,
              cell.uuid == vaultUUID else {
            return .refused(.vaultBindingMismatch)
        }
        // The group cell answers for the group too: one whose file names
        // another group, or that is not the cell recorded, refuses it.
        if let groupUUID = entry.state.groupCellUUID {
            guard let group = await resolver.liveNamedCell(named: entry.definition.names.group) as? GroupEntityCell,
                  group.uuid == groupUUID else {
                return .refused(.groupBindingMismatch)
            }
            if case .unbound(let code, _) = await group.binding() {
                return .refused(code)
            }
        }
        let phase = await cell.currentPhase()
        switch phase {
        case .refused(let code):
            return .refused(code)
        case .storeFailed:
            return .refused(.cellStorageUnavailable)
        case .ready, .awaitingGenesis:
            if stoppedByHost || cell.stopRecord != nil {
                return .stopped
            }
            return phase == .ready ? .ready : .awaitingGenesis
        }
    }

    // MARK: The node ledger

    /// Opens the node ledger once per host and returns how far it can be
    /// relied on. A ledger that is unavailable once stays so for the life of
    /// the host: it is never taken as empty, and a restart reads it again.
    func openNodeLedger() async -> GroupLedgerReading {
        if let opened = openedLedger {
            return await opened.book.reading
        }
        let nodeKey = nodeOwnerKey
        var knownHeads: [GroupLedgerHead] = []
        do {
            if let external = try await adapters.ledgerAnchoring.externalHead() {
                knownHeads.append(external)
            }
        } catch {
            return .unavailable
        }
        let anchor: GroupNodeAnchor?
        switch await adapters.nodeAnchor.load() {
        case .unavailable:
            return .unavailable
        case .none:
            anchor = nil
        case .found(let found):
            anchor = found
        }
        if let head = anchor?.head {
            knownHeads.append(head)
        }

        guard let directoryUUID = anchor?.directoryCellUUID else {
            // No ledger was ever stored here. With a head known from
            // anywhere, one was, and has been taken away.
            guard knownHeads.isEmpty else {
                return .invalid(.sequenceRegression)
            }
            return await foundNodeLedger()
        }

        let cell: GroupDirectoryCell
        switch await restoreDirectoryCell(uuid: directoryUUID) {
        case .restored(let restored):
            cell = restored
        case .missing:
            // The node anchor names a ledger storage does not hold.
            return .invalid(.sequenceRegression)
        case .unavailable:
            return .unavailable
        }
        let lookup: GroupLedgerLookup = cell.ledger.map { .found($0) } ?? .none
        let reading = GroupLedgerReading(lookup, nodeKey: nodeKey, knownHeads: knownHeads)
        guard case .verified = reading, let ledger = cell.ledger,
              let book = try? makeBook(on: ledger, cell: cell, knownHeads: knownHeads) else {
            return reading
        }
        openedLedger = (book, cell)
        return await book.reading
    }

    /// A node that has never had a ledger: the directory cell is built and
    /// stored with an empty ledger the node owner signs, and then the node
    /// anchor names both.
    private func foundNodeLedger() async -> GroupLedgerReading {
        let nodeKey = nodeOwnerKey
        let name = GroupDirectoryCell.cellName
        do {
            try await addResolve(
                named: name, identityDomain: "group-directory", owner: nodeOwner, type: GroupDirectoryCell.self)
        } catch {
            return .unavailable
        }
        guard let made = try? await resolver.cellAtEndpoint(endpoint: Self.endpoint(name), requester: nodeOwner),
              let cell = made as? GroupDirectoryCell else {
            await withdrawResolve(named: name)
            return .unavailable
        }
        let signer = GroupNodeSigner(nodeOwner)
        do {
            let signature = try await signer.sign(try GroupLedger.emptySigningData(nodeKey: nodeKey))
            let empty = try GroupLedger.empty(nodeKey: nodeKey, signature: signature)
            try await cell.store(empty, replacing: nil)
            try await adapters.nodeAnchor.store(GroupNodeAnchor(directoryCellUUID: cell.uuid, head: empty.head))
            if case .external(let external) = adapters.ledgerAnchoring {
                try await external.publish(empty.head)
            }
            let book = try makeBook(on: empty, cell: cell, knownHeads: [])
            openedLedger = (book, cell)
            useLedger(book)
            return await book.reading
        } catch {
            await withdrawResolve(named: name)
            return .unavailable
        }
    }

    private func makeBook(
        on ledger: GroupLedger, cell: GroupDirectoryCell, knownHeads: [GroupLedgerHead]
    ) throws -> GroupLedgerBook {
        let reference = GroupDirectoryCellReference(cell)
        let signer = GroupNodeSigner(nodeOwner)
        let nodeAnchor = adapters.nodeAnchor
        let anchoring = adapters.ledgerAnchoring
        let book = try GroupLedgerBook(
            opening: ledger,
            nodeKey: nodeOwnerKey,
            knownHeads: knownHeads,
            sign: { data in try await signer.sign(data) },
            store: { next, replacing in
                guard let cell = reference.cell else { throw GroupLedgerError.unavailable }
                do {
                    try await cell.store(next, replacing: replacing)
                } catch GroupDirectoryCellError.headMoved {
                    throw GroupLedgerError.headMoved
                }
                // The anchor and the external head follow the cell: a head
                // they name is always one the cell holds or held.
                try await nodeAnchor.store(GroupNodeAnchor(directoryCellUUID: cell.uuid, head: next.head))
                if case .external(let external) = anchoring {
                    try await external.publish(next.head)
                }
            })
        useLedger(book)
        return book
    }

    private enum DirectoryCellRestore {
        case restored(GroupDirectoryCell)
        case missing
        /// Storage did not answer, or holds something that is not the node
        /// owner's directory cell.
        case unavailable
    }

    /// The directory cell storage holds under `uuid`, owned by the node
    /// owner.
    private func restoreDirectoryCell(uuid: String) async -> DirectoryCellRestore {
        let name = GroupDirectoryCell.cellName
        if let live = await resolver.liveNamedCell(named: name) as? GroupDirectoryCell, live.uuid == uuid,
           addedResolve(named: name) {
            return .restored(live)
        }
        do {
            try resolver.registerPersistedCellType(GroupDirectoryCell.self)
        } catch {
            return .unavailable
        }
        switch await resolver.loadTypedEmitCellResultFromOwnStorage(with: uuid) {
        case .loaded(let found):
            guard let stored = found as? GroupDirectoryCell, stored.uuid == uuid,
                  let owner = try? IdentityLinkProtocolService.descriptor(for: stored.storedOwnerIdentity),
                  GroupKeyMaterial.same(owner, nodeOwnerKey) else {
                return .unavailable
            }
        case .missing:
            return .missing
        case .unavailable:
            return .unavailable
        }
        do {
            try await addResolve(
                named: name, identityDomain: "group-directory", owner: nodeOwner, type: GroupDirectoryCell.self)
        } catch {
            return .unavailable
        }
        switch await resolver.restorePersistedNamedScaffoldCellFromOwnStorage(
            uuid: uuid, named: name, as: GroupDirectoryCell.self, requester: nodeOwner,
            authorization: CellResolverRecoveryAuthorization()
        ) {
        case .restored(let restored):
            if let cell = restored as? GroupDirectoryCell, cell.uuid == uuid {
                return .restored(cell)
            }
            await withdrawResolve(named: name)
            return .unavailable
        case .missing:
            await withdrawResolve(named: name)
            return .missing
        case .unavailable:
            await withdrawResolve(named: name)
            return .unavailable
        case .rejected:
            await withdrawResolve(named: name)
            return .unavailable
        }
    }
}
