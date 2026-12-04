// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

// Starting the groups of one host: definitions in, one report out.
//
// The order is fixed. The node ledger is read first, and not written: the
// names it ever recorded are held, and the groups it declares are known.
// Then everything that is the host's configuration is checked, and a fault
// there throws before any group is registered: two definitions that may not
// share a node, a group identity that is missing or is another key, a cell
// name the resolver or the table holds for something else, a stop for an
// anchor nobody runs. Only then is a node that has no ledger given one, and
// the node's status marks loaded. Only then does any cell exist.
//
// From there each group goes on its own. Storage that cannot be restored,
// a ledger that cannot be read, a cell file that is gone, an identity or
// custody that answered the check and not the registration: each refuses
// the group it belongs to, with a fixed code, and the next group starts as
// if nothing happened. Nothing is created that the ledger does not allow, no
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
/// of this start that was not registered before: every check that throws
/// runs before the first group is registered. The one exception is
/// `stopNotTaken`, which can only be seen once its group is registered.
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
    /// A configured stop did not take on a group that is not otherwise
    /// refused and not listed as optional. Thrown once every group of the
    /// start has been started, with the group held refused
    /// (`restore_failed`), so it never serves; the other groups of the start
    /// stay registered. A later start in the same process that is given the
    /// group with a configured stop throws it again. On an optional group the
    /// refusal is in the report and nothing is thrown.
    case stopNotTaken(GroupAnchor)
    /// The process's status registry is bound for its life
    /// (`GroupStatusHighWaterMarks.bind(_:to:)`) to another node anchor
    /// store than this host's. Hosts bind it together, each to its own.
    case statusRegistryBoundElsewhere
}

/// What a start found, one line per group.
public struct GroupRegistrationReport: Equatable, Sendable {
    public struct Group: Equatable, Sendable {
        public let anchor: GroupAnchor
        public let status: GroupStatus
        public let trustTier: GroupTrustTier
        /// The group's issuer DID (`GroupDefinition.issuerDID()`), from the
        /// definition the host registered. Nil for a refused group: a
        /// refused definition may not be the group that runs, and nothing it
        /// names should be listed. Naming it grants no trust; a node owner
        /// lists it per context with `trust.list`.
        public let issuerDID: String?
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
    /// on a group not listed as optional, before any group is registered,
    /// and `GroupStartError.stopNotTaken` once every group of the start has
    /// been started, for a configured stop that did not take on such a
    /// group, at this start and at every later one given it. Storage and the ledger never throw: a group whose storage or ledger
    /// cannot be relied on is refused in the report, and every other group
    /// starts. A configured stop for an anchor the start does not know is
    /// a typo and throws when the ledger was read; when it could not be,
    /// the stop is reported under its anchor, refused with the ledger's
    /// code.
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

        var configuredStops: [GroupAnchor: GroupTableStop] = [:]
        let stoppedAt = ISO8601DateFormatter().string(from: context.now)
        for (anchor, raw) in options.configStops {
            let reason = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard GroupLedgerRecord.reasonLengths.contains(reason.count), GroupLedgerRecord.isReason(reason) else {
                throw GroupStartError.stopReasonInvalid(anchor)
            }
            configuredStops[anchor] = GroupTableStop(reason: reason, at: stoppedAt)
        }

        // 2. The node ledger as storage holds it, read and not written: a
        // node that has none gets one only after the configuration passed.
        // Every name it ever recorded is protected, and every group declared
        // in it and not in the files runs too.
        let held = await openNodeLedger(founding: false)
        var ledgerDefinitions: [GroupDefinition] = []
        if case .verified(let view) = held {
            let offered = Set(definitions.map(\.anchor))
            for group in view.groups {
                guard let declaration = group.declaration, let definition = declaration.definition else { continue }
                let retiring = group.isAbandoned && offered.contains(group.anchor) == false
                    && resolver.groupTable.entry(for: group.anchor) == nil
                try? resolver.groupTable.protect(
                    definition.names, for: group.anchor, retiring: retiring, by: attachment)
                // A declared group runs from the ledger alone, and so does a
                // group created from a surface once its cells are recorded.
                // A reservation without cells has nothing to run yet.
                if declaration.kind == .declared || group.cells != nil, group.isAbandoned == false,
                   offered.contains(group.anchor) == false {
                    ledgerDefinitions.append(definition)
                }
            }
        }

        // 3. Each group's configuration, before anything is registered: the
        // identities, the resolver's names, and the table as it stands with
        // the ledger's names held. A start that passes this registers its
        // groups; what fails later is held as that group's refusal.
        // The host's own name authority is asked only beside a ledger that
        // was read, or that the node does not have yet: with a ledger that
        // could not be read or did not verify, nobody can say which stored
        // cells are the groups' own, and every group is held as the
        // ledger's refusal (step 5) instead of as a name collision.
        var refusedEarly: [GroupAnchor: GroupEntityRefusal] = [:]
        for definition in definitions {
            var askNameAuthority = false
            var cellsRecorded = false
            switch held {
            case .verified(let view):
                askNameAuthority = true
                cellsRecorded = view.group(definition.anchor)?.cells != nil
            case .absent:
                askNameAuthority = true
            case .unavailable, .invalid:
                break
            }
            var fault = await configurationFault(of: definition)
            if fault == nil, askNameAuthority {
                fault = await nameAuthorityFault(of: definition.names, cellsRecorded: cellsRecorded)
            }
            if let code = fault {
                guard options.optional.contains(definition.anchor) else {
                    throw GroupStartError.group(definition.anchor, code)
                }
                refusedEarly[definition.anchor] = code
            }
        }
        // A stop for an anchor nobody runs is a typo, and fails the start,
        // when the ledger could be read. When it could not, the anchor may be
        // one of its groups: none of them runs, and the stop is reported.
        let known = Set((definitions + ledgerDefinitions).map(\.anchor))
        var stopsWithoutGroup: [GroupAnchor] = []
        for anchor in configuredStops.keys.sorted(by: { $0.id < $1.id }) where known.contains(anchor) == false {
            switch held {
            case .verified, .absent:
                throw GroupStartError.unknownStopAnchor(anchor.id)
            case .unavailable, .invalid:
                stopsWithoutGroup.append(anchor)
            }
        }

        // 4. The node ledger, founded here when the node has none, then the
        // node's status marks. Both before any cell exists.
        let reading = held == .absent ? await openNodeLedger(founding: true) : held
        var ledgerRefusal = reading.refusal
        do {
            try await GroupStatusHighWaterMarks.bind(
                CredentialStatusRegistry.shared, to: adapters.nodeAnchor, heldBy: attachment)
        } catch GroupNodeAnchorStoreError.registryBoundToAnotherStore {
            throw GroupStartError.statusRegistryBoundElsewhere
        } catch {
            // Marks that were not loaded would let an older status list in.
            ledgerRefusal = ledgerRefusal ?? .ledgerUnavailable
        }

        // Reservations whose time ran out without cells are released, and
        // their keys withdrawn, before any group is started.
        if ledgerRefusal == nil {
            await releaseExpiredReservations()
        }

        // 5. Each group on its own.
        var lines: [GroupRegistrationReport.Group] = []
        var stopNotTaken: GroupAnchor?
        for definition in definitions + ledgerDefinitions {
            let anchor = definition.anchor
            let tier = adapters.ledgerAnchoring.tier(for: definition.trust)
            if let code = refusedEarly[anchor] {
                lines.append(GroupRegistrationReport.Group(
                    anchor: anchor, status: .refused(code), trustTier: tier, issuerDID: nil,
                    groupCellUUID: nil, vaultCellUUID: nil, configuredStop: configuredStops[anchor] != nil))
                continue
            }
            do {
                try await startGroup(
                    definition, reading: reading, ledgerRefusal: ledgerRefusal,
                    configuredStop: configuredStops[anchor])
            } catch let refused as GroupEntityRefused {
                // Step 3 passed for this group, so this is not the
                // configuration: an identity or custody that answered then
                // and not now. Other groups of this start may be registered
                // already, so it is held as this group's refusal.
                if entry(for: anchor) != nil {
                    _ = try? refuse(anchor, refused.code)
                } else {
                    lines.append(GroupRegistrationReport.Group(
                        anchor: anchor, status: .refused(refused.code), trustTier: tier, issuerDID: nil,
                        groupCellUUID: nil, vaultCellUUID: nil, configuredStop: configuredStops[anchor] != nil))
                    continue
                }
            }
            // A creation from a surface that stopped before its group was
            // founded, and whose reservation has run out, is abandoned.
            if ledgerRefusal == nil {
                await settleIncompleteCreation(anchor)
            }
            // A configured stop that did not take refuses the group: it never
            // serves without the stop it was configured with. On a group not
            // listed as optional it is a configuration fault too, and the
            // start throws once the group is held refused.
            if configuredStops[anchor] != nil, await configuredStopTook(anchor) == false {
                _ = try? refuse(anchor, .restoreFailed)
                if options.optional.contains(anchor) == false {
                    configuredStopsNotTaken.insert(anchor)
                    stopNotTaken = stopNotTaken ?? anchor
                }
            }
            let entry = self.entry(for: anchor)
            let status = await self.status(of: anchor) ?? .refused(.notRegistered)
            lines.append(GroupRegistrationReport.Group(
                anchor: anchor, status: status, trustTier: tier,
                issuerDID: status.refusalCode == nil ? entry.flatMap { try? $0.definition.issuerDID() } : nil,
                groupCellUUID: entry?.state.groupCellUUID, vaultCellUUID: entry?.state.vaultCellUUID,
                configuredStop: entry?.state.configuredStop != nil))
        }
        for anchor in stopsWithoutGroup {
            lines.append(GroupRegistrationReport.Group(
                anchor: anchor, status: .refused(ledgerRefusal ?? .ledgerUnavailable),
                trustTier: adapters.ledgerAnchoring.ledgerTier, issuerDID: nil,
                groupCellUUID: nil, vaultCellUUID: nil, configuredStop: true))
        }
        if let stopNotTaken {
            throw GroupStartError.stopNotTaken(stopNotTaken)
        }
        return GroupRegistrationReport(groups: lines, ledgerRefusal: ledgerRefusal)
    }

    /// Whether the stop the configuration holds for `anchor` is in place, or
    /// the group is refused anyway. A group the table holds without the
    /// stop, or not at all, did not take it.
    private func configuredStopTook(_ anchor: GroupAnchor) async -> Bool {
        // Refused for it by an earlier start: refused, and still not taken.
        guard configuredStopsNotTaken.contains(anchor) == false else { return false }
        guard let held = entry(for: anchor) else { return false }
        if held.state.refusal != nil { return true }
        guard held.state.configuredStop != nil else { return false }
        // The table holds it; the group answers as stopped, or is refused.
        switch await status(of: anchor) {
        case .stopped?, .refused?: return true
        case .ready?, .awaitingGenesis?, nil: return false
        }
    }

    /// What in the host's configuration keeps `definition` from running, or
    /// nil. Looks identities up and never creates one; touches nothing.
    func configurationFault(of definition: GroupDefinition) async -> GroupEntityRefusal? {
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
        // What the table would refuse: groups registered by earlier starts
        // or calls, and the names the node ledger holds.
        if let refusal = resolver.groupTable.registrationRefusal(for: definition) {
            return refusal.refusal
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

    /// Whether the host's own name authority holds a cell name of `names`
    /// that the node ledger does not: a stored cell the ledger has no
    /// `cells` record for, which new cells would collide with. Answers the
    /// name-collision refusal, `definition_conflict`, also when the host's
    /// authority does not answer: a name nobody can say is free is treated
    /// as taken. A group whose cells the ledger records is the ledger's, and
    /// is not asked about. Without a host authority there is no fault.
    func nameAuthorityFault(of names: GroupNames, cellsRecorded: Bool) async -> GroupEntityRefusal? {
        guard cellsRecorded == false, adapters.additionalNameAuthority != nil else { return nil }
        for name in [names.group, names.vault] {
            if await adapters.nameMapping(forCellNamed: name, ledger: .notMapped) != .notMapped {
                return GroupTableRefusal.duplicateCellName.refusal
            }
        }
        return nil
    }

    /// Registers one group and restores or founds its cells, as the ledger
    /// says. Throws `GroupEntityRefused` only for what `configurationFault`
    /// checks; everything else is held as the group's refusal.
    func startGroup(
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
        if ledgerRefusal == nil {
            applyLedgerWindow(definition, reading: reading)
        }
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
    func foundCells(_ definition: GroupDefinition) async throws {
        let anchor = definition.anchor
        let owner = try await cellOwner(of: definition)
        guard let book = openedLedger?.book else {
            try refuse(anchor, .ledgerUnavailable)
            return
        }
        // Asked again where the cells are built: a stored cell the host's
        // authority took the name for since the last check is never
        // shadowed by a new one.
        if let code = await nameAuthorityFault(of: definition.names, cellsRecorded: false) {
            try refuse(anchor, code)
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
            // The cell's ledger decides: a write that landed in it before
            // the anchor or the external head failed is the record.
            var recorded = false
            if case .verified(let view) = await book.reading, let cells = view.group(anchor)?.cells {
                recorded = cells.groupCellUUID == group.uuid && cells.vaultCellUUID == vault.uuid
            }
            if recorded == false {
                // Not recorded, or not known to be. The two files stay where
                // they are and are never served under these names in this
                // process.
                await withdrawResolve(named: definition.names.vault)
                await withdrawResolve(named: definition.names.group)
                try refuse(anchor, .ledgerUnavailable)
                return
            }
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
        await registerMembershipCell(definition, owner: owner)
    }

    /// Registers the group's membership cell beside a group cell the host
    /// has bound, with the same owner identity (design decision 2). The
    /// cell holds nothing of its own, so it is not stored and not in the
    /// node ledger: every start registers it again. A name another cell
    /// holds, or any step that fails, leaves the group without one: nobody
    /// then reaches its keys, and the group cell serves as before.
    /// Purpose access-in-agreement (iteration 6).
    func registerMembershipCell(_ definition: GroupDefinition, owner: Identity) async {
        let anchor = definition.anchor
        guard let entry = entry(for: anchor), entry.state.refusal == nil,
              entry.state.groupCellUUID != nil, entry.state.membershipCellUUID == nil else {
            return
        }
        let name = definition.names.membership
        func skip(_ why: String) async {
            CellBase.diagnosticLog(
                "GroupEntityHost: no membership cell for \(anchor.id): \(why)",
                domain: .lifecycle
            )
        }
        guard resolver.groupTable.holdsCellName(name) == false,
              await resolver.resolveOwnerPolicy(named: name) == nil else {
            return await skip("name_taken")
        }
        do {
            try await addResolve(
                named: name, identityDomain: anchor.ownerContext, owner: owner, type: GroupMembershipCell.self,
                persistency: .ephemeral)
        } catch {
            return await skip("resolve_refused")
        }
        guard let made = try? await resolver.cellAtEndpoint(endpoint: Self.endpoint(name), requester: owner),
              let cell = made as? GroupMembershipCell else {
            await withdrawResolve(named: name)
            return await skip("cell_unavailable")
        }
        do {
            try update(anchor) { $0.membershipCellUUID = cell.uuid }
        } catch {
            await withdrawResolve(named: name)
            return await skip("binding_refused")
        }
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
            // What the cell read from its own file answers too: a log that
            // does not decode, that is another group's, or that the vault or
            // the catalogue does not bear out refuses the group here, as it
            // refuses every call to the cell, and not only once a call has
            // reached it.
            if case .refused(let code) = group.phase(await group.startedView()) {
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
    ///
    /// A node with no ledger anywhere answers `absent` unless `founding`,
    /// and then gets a new, empty one. "No ledger anywhere" means: no node
    /// anchor, no external head, and no directory cell in storage under the
    /// node owner's directory UUID. A node anchor that was lost while that
    /// cell is still stored is a ledger taken away, never a new node.
    func openNodeLedger(founding: Bool = true) async -> GroupLedgerReading {
        if let opened = openedLedger {
            return await opened.book.recoveredReading()
        }
        let nodeKey = nodeOwnerKey
        var knownHeads: [GroupLedgerHead] = []
        let externalHead: GroupLedgerHead?
        do {
            externalHead = try await adapters.ledgerAnchoring.externalHead()
        } catch {
            return .unavailable
        }
        if let externalHead {
            knownHeads.append(externalHead)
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
            switch await probeDirectoryCell() {
            case .holdsRecords:
                // Storage holds the node's directory cell with records in
                // it: the anchor that named it is gone, and the ledger is
                // not empty.
                return .invalid(.sequenceRegression)
            case .unavailable:
                return .unavailable
            case .holdsNothing(let uuid):
                // A founding that stopped between the cell and the anchor:
                // the cell holds no record, so taking it up loses nothing.
                return founding ? await foundNodeLedger(adopting: uuid) : .absent
            case .missing:
                return founding ? await foundNodeLedger(adopting: nil) : .absent
            }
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
        guard case .verified = reading, let ledger = cell.ledger else {
            return reading
        }
        // A head the external anchor does not hold yet (a publish that
        // failed after the cell and the node anchor took the write) is
        // published before anything relies on the ledger: a tail only this
        // node knows could be cut back unseen. An anchor that does not take
        // it leaves the ledger unavailable, as one that does not answer does.
        if case .external(let external) = adapters.ledgerAnchoring, externalHead != ledger.head {
            do {
                try await external.publish(ledger.head)
            } catch {
                return .unavailable
            }
        }
        guard let book = try? makeBook(on: ledger, cell: cell, knownHeads: knownHeads) else {
            return reading
        }
        openedLedger = (book, cell)
        cell.attach(to: self)
        return await book.reading
    }

    private enum DirectoryCellProbe {
        case missing
        /// The node owner's directory cell, with no ledger or with an empty
        /// one the node owner signed.
        case holdsNothing(String)
        /// Anything else under the directory UUID: a ledger with records, or
        /// one that does not verify.
        case holdsRecords
        case unavailable
    }

    /// What storage holds under the node owner's directory UUID. Read only;
    /// nothing is registered or resolved.
    private func probeDirectoryCell() async -> DirectoryCellProbe {
        guard let fingerprint = nodeOwner.signingPublicKeyFingerprint else {
            return .unavailable
        }
        do {
            try resolver.registerPersistedCellType(GroupDirectoryCell.self)
        } catch {
            return .unavailable
        }
        let uuid = GroupDirectoryCell.uuid(forNodeOwnerFingerprint: fingerprint)
        switch await resolver.loadTypedEmitCellResultFromOwnStorage(with: uuid) {
        case .loaded(let found):
            guard let stored = found as? GroupDirectoryCell, stored.uuid == uuid,
                  let owner = try? IdentityLinkProtocolService.descriptor(for: stored.storedOwnerIdentity),
                  GroupKeyMaterial.same(owner, nodeOwnerKey) else {
                return .holdsRecords
            }
            guard let ledger = stored.ledger else {
                return .holdsNothing(uuid)
            }
            guard ledger.records.isEmpty, case .verified = ledger.read(nodeKey: nodeOwnerKey) else {
                return .holdsRecords
            }
            return .holdsNothing(uuid)
        case .missing:
            return .missing
        case .unavailable:
            return .unavailable
        }
    }

    /// A node that has never had a ledger: the directory cell is built and
    /// stored with an empty ledger the node owner signs, and then the node
    /// anchor names both.
    ///
    /// With `adopting`, the directory cell storage holds under that UUID,
    /// which holds no record, is taken up instead of a new one: a founding
    /// that stopped between storing the cell and storing the anchor.
    private func foundNodeLedger(adopting: String?) async -> GroupLedgerReading {
        let nodeKey = nodeOwnerKey
        let name = GroupDirectoryCell.cellName
        let cell: GroupDirectoryCell
        if let adopting {
            guard case .restored(let restored) = await restoreDirectoryCell(uuid: adopting) else {
                return .unavailable
            }
            cell = restored
        } else {
            do {
                try await addResolve(
                    named: name, identityDomain: "group-directory", owner: nodeOwner, type: GroupDirectoryCell.self)
            } catch {
                return .unavailable
            }
            guard let made = try? await resolver.cellAtEndpoint(endpoint: Self.endpoint(name), requester: nodeOwner),
                  let fresh = made as? GroupDirectoryCell,
                  let fingerprint = nodeOwner.signingPublicKeyFingerprint,
                  fresh.uuid == GroupDirectoryCell.uuid(forNodeOwnerFingerprint: fingerprint) else {
                await withdrawResolve(named: name)
                return .unavailable
            }
            cell = fresh
        }
        let signer = GroupNodeSigner(nodeOwner)
        do {
            let empty: GroupLedger
            if let held = cell.ledger {
                guard held.records.isEmpty, case .verified = held.read(nodeKey: nodeKey) else {
                    throw GroupLedgerError.unavailable
                }
                empty = held
            } else {
                let signature = try await signer.sign(try GroupLedger.emptySigningData(nodeKey: nodeKey))
                empty = try GroupLedger.empty(nodeKey: nodeKey, signature: signature)
                try await cell.store(empty, replacing: nil)
            }
            try await adapters.nodeAnchor.store(GroupNodeAnchor(directoryCellUUID: cell.uuid, head: empty.head))
            if case .external(let external) = adapters.ledgerAnchoring {
                try await external.publish(empty.head)
            }
            let book = try makeBook(on: empty, cell: cell, knownHeads: [])
            openedLedger = (book, cell)
            useLedger(book)
            cell.attach(to: self)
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
            },
            // After a failed write, the ledger the cell holds: the cell keeps
            // the ledger it had unless the write was confirmed. Under external
            // anchoring only once the external anchor holds its head: a head
            // whose publish failed is known only to this node, and whoever
            // holds the disk could cut it back unseen. Until a publish takes,
            // the book stays unavailable, and a stop is not reported as
            // recorded.
            reload: {
                guard let ledger = reference.cell?.ledger else { return nil }
                guard case .external(let external) = anchoring else { return ledger }
                if let published = try? await external.latest(), published == ledger.head {
                    return ledger
                }
                do {
                    try await external.publish(ledger.head)
                } catch {
                    return nil
                }
                return ledger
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
