// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

// The groups one resolver hosts. Every resolver has its own table, and a
// group cell reaches it through its own resolver, never through a process
// static. A cell finds its group by the fingerprint of its proven owner
// signing key: nothing the cell has stored selects the group.
//
// One host attaches to a table, once, and only that host writes to it. No
// two groups in a table share an anchor, a cell name, a cell owner key, a
// custodian key or a folded display name, and the first registration of a
// group stays, with the adapters it came with.

/// Why the table did not take what it was offered. Fixed codes.
enum GroupTableRefusal: String, Error, Equatable, Sendable, CaseIterable {
    /// A host is already attached to this resolver.
    case hostAlreadyAttached = "host_already_attached"
    /// The caller is not the host attached to this resolver.
    case notTheAttachedHost = "not_the_attached_host"
    /// The anchor is registered with another definition.
    case definitionConflict = "definition_conflict"
    case duplicateCellName = "duplicate_cell_name"
    /// A cell owner key or custodian key is a group key of another group.
    case duplicateGroupKey = "duplicate_group_key"
    case founderIsGroupIdentity = "founder_is_group_identity"
    case displayNameTaken = "display_name_taken"
    /// The definition's cell owner key has no fingerprint to file it under.
    case ownerKeyUnusable = "owner_key_unusable"
    /// The anchor was given up and is never used again.
    case anchorRetired = "anchor_retired"
    case notRegistered = "not_registered"
    /// The cell is another group's, or the group's other cell.
    case cellTaken = "cell_taken"
    /// The group already has another cell in this place.
    case groupCellFixed = "group_cell_fixed"
    case vaultCellFixed = "vault_cell_fixed"
    case membershipCellFixed = "membership_cell_fixed"

    /// The code a group, or its host, answers with.
    var refusal: GroupEntityRefusal {
        switch self {
        case .hostAlreadyAttached, .notTheAttachedHost:
            return .hostAlreadyAttached
        case .definitionConflict, .duplicateCellName, .duplicateGroupKey, .founderIsGroupIdentity,
             .ownerKeyUnusable, .anchorRetired:
            return .definitionConflict
        case .displayNameTaken:
            return .displayNameTaken
        case .notRegistered:
            return .notRegistered
        case .cellTaken, .groupCellFixed, .membershipCellFixed:
            return .groupBindingMismatch
        case .vaultCellFixed:
            return .vaultBindingMismatch
        }
    }

    init(_ conflict: GroupDefinitionConflict) {
        switch conflict {
        case .anchor: self = .definitionConflict
        case .cellName: self = .duplicateCellName
        case .groupKey: self = .duplicateGroupKey
        case .founderIsGroupIdentity: self = .founderIsGroupIdentity
        case .displayName: self = .displayNameTaken
        }
    }
}

/// What the one host attached to a table holds. Only the table makes one,
/// and every write to the table asks for it.
final class GroupHostAttachment: Sendable {
    /// What the host told the table about itself when it attached. Fixed for
    /// the life of the table.
    let context: GroupHostContext?

    fileprivate init(context: GroupHostContext?) {
        self.context = context
    }
}

/// What a group cell needs from the host of its resolver, beside its own
/// group's entry: where owner keys are proven, who the operator is, and the
/// time. A cell reads it through its own resolver's table, never from a
/// process static.
struct GroupHostContext: @unchecked Sendable {
    /// The identity vault the host was built on. A reference type.
    let identityVault: IdentityVaultProtocol
    /// The node owner's public key: the operator of every group here.
    let nodeOwnerKey: IdentityPublicKeyDescriptor
    /// The system clock on a production host. A test host fixes its own at
    /// construction; there is no setter.
    let clock: @Sendable () -> Date
    /// How often a ready vault cell offers its status list to the node again.
    let heartbeatInterval: TimeInterval
    /// True for a host made by the test support. Every state says so.
    let isTestHost: Bool
    /// Where a stop or a resume is recorded before it takes effect.
    let operatorRecords: GroupOperatorRecordsReference

    var now: Date { clock() }
}

/// Records an operator's stop or resume of one group in the node ledger and
/// in the group's table entry, in that order.
protocol GroupOperatorRecording: AnyObject, Sendable {
    /// Returns once the ledger holds a stop for the group, also when it held
    /// one already.
    func recordStop(of anchor: GroupAnchor, reason: String) async throws
    /// Returns once the ledger holds a resume after the group's stop. Throws
    /// `GroupOperatorRecordError.notStopped` when the ledger holds no stop.
    func recordResume(of anchor: GroupAnchor) async throws
    /// Returns once the ledger holds the group's `active` record, also when
    /// it held one already, and the entry says the group was founded.
    func recordFounded(of anchor: GroupAnchor) async throws
}

enum GroupOperatorRecordError: Error, Equatable, Sendable {
    /// The host has no ledger to write to, or the write did not land.
    case ledgerUnavailable
    /// The ledger holds no stop for the group, so there is nothing to lift.
    case notStopped
}

/// The recorder of stops and resumes of one host. Held strongly: the
/// context is in the resolver's table, so the recorder is there for as long
/// as cells of the table serve, whether or not the application kept its host
/// object. The recorder must not hold the table or the host strongly.
final class GroupOperatorRecordsReference: Sendable {
    private let recorder: (any GroupOperatorRecording)?

    init(_ recorder: (any GroupOperatorRecording)? = nil) {
        self.recorder = recorder
    }

    var current: (any GroupOperatorRecording)? { recorder }
}

/// An operator stop as the table holds it.
struct GroupTableStop: Equatable, Sendable {
    var reason: String
    var at: String
}

/// One group in a resolver's table.
struct GroupTableEntry: Sendable {
    /// What the host may change about a group after it is registered.
    struct State: Equatable, Sendable {
        /// The group's two cells, set when the host restores or creates
        /// them. Once set, a cell stays.
        var groupCellUUID: String?
        var vaultCellUUID: String?
        /// The group's membership cell, set when the host registers it
        /// beside a group cell it has bound. It holds nothing of its own and
        /// is in no ledger: each start registers it again. Once set in a
        /// table, it stays.
        var membershipCellUUID: String?
        /// Why the group does not serve. One group's refusal is its own.
        var refusal: GroupEntityRefusal?
        /// The stop the node ledger holds. A resume through the operator
        /// contract lifts it.
        var stop: GroupTableStop?
        /// A stop the node's configuration holds. Nothing a cell answers to
        /// lifts it; it stays for the life of the table.
        var configuredStop: GroupTableStop?
        /// Until when empty storage may become this group, as the host read
        /// it from the group's trust anchor. nil: never.
        var genesisOpenUntil: Date?
        /// The node has recorded that the group was created. Empty storage
        /// is then never the group again, whatever the window says. Once
        /// true it stays true.
        var genesisRecorded = false
    }

    let definition: GroupDefinition
    /// The adapters of the host that registered the group first.
    let adapters: GroupHostAdapters
    /// What the entry is filed under: the fingerprint of the cell owner key.
    let ownerKeyFingerprint: String
    fileprivate(set) var state: State

    var anchor: GroupAnchor { definition.anchor }
}

/// Whether a registration made the entry or found it.
enum GroupTableRegistration: Sendable {
    case registered(GroupTableEntry)
    /// The group was registered before with the same definition. The first
    /// entry and its adapters stand; what was offered now is dropped.
    case kept(GroupTableEntry)

    var entry: GroupTableEntry {
        switch self {
        case .registered(let entry), .kept(let entry): return entry
        }
    }
}

final class GroupResolverTable: @unchecked Sendable {
    private let lock = NSLock()
    private var attachment: GroupHostAttachment?
    /// By fingerprint of the cell owner key.
    private var entries: [String: GroupTableEntry] = [:]
    private var fingerprintByAnchor: [GroupAnchor: String] = [:]
    private var order: [GroupAnchor] = []
    /// Folded cell name to the anchor that holds it, registered or not.
    private var protectedNames: [String: GroupAnchor] = [:]
    private var retired: Set<GroupAnchor> = []

    init() {}

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    // MARK: The host

    /// Attaches the one host of this resolver. A second call throws
    /// `hostAlreadyAttached`, also after the first host is gone: a resolver
    /// that has had a host does not get another.
    func attachHost(context: GroupHostContext? = nil) throws -> GroupHostAttachment {
        try locked {
            guard attachment == nil else { throw GroupTableRefusal.hostAlreadyAttached }
            let made = GroupHostAttachment(context: context)
            attachment = made
            return made
        }
    }

    var hasHost: Bool {
        locked { attachment != nil }
    }

    /// What the attached host told the table about itself. nil when no host
    /// is attached, and for a host that told nothing.
    var hostContext: GroupHostContext? {
        locked { attachment?.context }
    }

    // Caller holds the lock.
    private func require(_ offered: GroupHostAttachment) throws {
        guard let attachment, attachment === offered else {
            throw GroupTableRefusal.notTheAttachedHost
        }
    }

    // MARK: Registering

    /// Registers a group under the fingerprint of its cell owner key.
    ///
    /// A group that is already registered with the same definition is kept
    /// as it was first registered, adapters included. Everything else that
    /// touches an existing group is refused and changes nothing: the same
    /// anchor with another definition, a cell name, a cell owner key or a
    /// custodian key another group has, a founder who is another group's
    /// identity, a display name that folds to another group's, a cell name
    /// held for another anchor, and an anchor that was retired.
    @discardableResult
    func register(
        _ definition: GroupDefinition, adapters: GroupHostAdapters, by host: GroupHostAttachment
    ) throws -> GroupTableRegistration {
        return try locked {
            try require(host)
            switch try admission(of: definition) {
            case .kept(let held):
                return .kept(held)
            case .new(let fingerprint):
                let entry = GroupTableEntry(
                    definition: definition, adapters: adapters, ownerKeyFingerprint: fingerprint,
                    state: GroupTableEntry.State())
                entries[fingerprint] = entry
                fingerprintByAnchor[definition.anchor] = fingerprint
                order.append(definition.anchor)
                for name in definition.names.foldedNames {
                    protectedNames[name] = definition.anchor
                }
                return .registered(entry)
            }
        }
    }

    /// What `register` would refuse `definition` with now, or nil when it
    /// would register or keep it. Changes nothing.
    func registrationRefusal(for definition: GroupDefinition) -> GroupTableRefusal? {
        locked {
            do {
                _ = try admission(of: definition)
                return nil
            } catch let refusal as GroupTableRefusal {
                return refusal
            } catch {
                return .definitionConflict
            }
        }
    }

    private enum Admission {
        case kept(GroupTableEntry)
        case new(fingerprint: String)
    }

    // Caller holds the lock. The one place `register` and
    // `registrationRefusal` decide, so the two never disagree.
    private func admission(of definition: GroupDefinition) throws -> Admission {
        guard let fingerprint = GroupKeyMaterial.fingerprint(of: definition.cellOwnerKey),
              GroupKeyMaterial.fingerprint(of: definition.custodianKey) != nil else {
            throw GroupTableRefusal.ownerKeyUnusable
        }
        let definitionHash: Data
        do {
            definitionHash = try definition.definitionHash()
        } catch {
            throw GroupTableRefusal.definitionConflict
        }
        guard retired.contains(definition.anchor) == false else {
            throw GroupTableRefusal.anchorRetired
        }
        if let heldFingerprint = fingerprintByAnchor[definition.anchor], let held = entries[heldFingerprint] {
            guard heldFingerprint == fingerprint,
                  (try? held.definition.definitionHash()) == definitionHash else {
                throw GroupTableRefusal.definitionConflict
            }
            return .kept(held)
        }
        guard entries[fingerprint] == nil else {
            throw GroupTableRefusal.duplicateGroupKey
        }
        for held in entries.values {
            if let conflict = held.definition.conflict(with: definition) {
                throw GroupTableRefusal(conflict)
            }
        }
        for name in definition.names.foldedNames {
            if let holder = protectedNames[name], holder != definition.anchor {
                throw GroupTableRefusal.duplicateCellName
            }
        }
        return .new(fingerprint: fingerprint)
    }

    /// Holds cell names for an anchor that is not, or not yet, registered:
    /// a group the ledger records and the host does not serve. With
    /// `retiring` the anchor itself can never be registered here.
    func protect(
        _ names: GroupNames, for anchor: GroupAnchor, retiring: Bool = false, by host: GroupHostAttachment
    ) throws {
        try locked {
            try require(host)
            for name in names.foldedNames {
                if let holder = protectedNames[name], holder != anchor {
                    throw GroupTableRefusal.duplicateCellName
                }
            }
            if retiring {
                guard fingerprintByAnchor[anchor] == nil else {
                    throw GroupTableRefusal.definitionConflict
                }
                retired.insert(anchor)
            }
            for name in names.foldedNames {
                protectedNames[name] = anchor
            }
        }
    }

    /// Changes what the host may change about one group. The definition,
    /// the adapters and the key the entry is filed under cannot be changed.
    ///
    /// A cell, once set, stays: a group does not get another group cell or
    /// vault cell in the life of the table, and no cell is two groups' or
    /// both cells of one.
    @discardableResult
    func update(
        _ anchor: GroupAnchor, by host: GroupHostAttachment,
        _ change: (inout GroupTableEntry.State) -> Void
    ) throws -> GroupTableEntry {
        try locked {
            try require(host)
            guard let fingerprint = fingerprintByAnchor[anchor], var entry = entries[fingerprint] else {
                throw GroupTableRefusal.notRegistered
            }
            var next = entry.state
            change(&next)
            if let held = entry.state.groupCellUUID, next.groupCellUUID != held {
                throw GroupTableRefusal.groupCellFixed
            }
            if let held = entry.state.vaultCellUUID, next.vaultCellUUID != held {
                throw GroupTableRefusal.vaultCellFixed
            }
            if let held = entry.state.membershipCellUUID, next.membershipCellUUID != held {
                throw GroupTableRefusal.membershipCellFixed
            }
            // What closes does not open again, and a configured stop stays.
            if entry.state.genesisRecorded {
                next.genesisRecorded = true
            }
            if next.genesisRecorded {
                next.genesisOpenUntil = nil
            }
            if let held = entry.state.configuredStop {
                next.configuredStop = held
            }
            #if DEBUG
            if dropsNewConfiguredStops, entry.state.configuredStop == nil {
                next.configuredStop = nil
            }
            #endif
            let cells = [next.groupCellUUID, next.vaultCellUUID, next.membershipCellUUID].compactMap { $0 }
            guard cells.allSatisfy({ $0.isEmpty == false }), Set(cells).count == cells.count else {
                throw GroupTableRefusal.cellTaken
            }
            for (otherFingerprint, other) in entries where otherFingerprint != fingerprint {
                let theirs = [other.state.groupCellUUID, other.state.vaultCellUUID, other.state.membershipCellUUID]
                    .compactMap { $0 }
                guard Set(theirs).isDisjoint(with: cells) else {
                    throw GroupTableRefusal.cellTaken
                }
            }
            entry.state = next
            entries[fingerprint] = entry
            return entry
        }
    }

    // MARK: Reading

    /// The group whose cell owner key has this fingerprint. A cell passes
    /// the fingerprint of the owner key it has just proven.
    func entry(forOwnerKeyFingerprint fingerprint: String) -> GroupTableEntry? {
        locked { entries[fingerprint] }
    }

    func entry(for anchor: GroupAnchor) -> GroupTableEntry? {
        locked { fingerprintByAnchor[anchor].flatMap { entries[$0] } }
    }

    /// Registered anchors, in the order they were registered.
    var anchors: [GroupAnchor] {
        locked { order }
    }

    /// Every cell name the table holds, registered or only protected, as
    /// folded by `GroupNames.folded`.
    var protectedCellNames: Set<String> {
        locked { Set(protectedNames.keys) }
    }

    /// Whether `name` is a cell name some group of this table holds.
    func holdsCellName(_ name: String) -> Bool {
        locked { protectedNames[GroupNames.folded(name)] != nil }
    }

    #if DEBUG
    private var dropsNewConfiguredStops = false

    /// Tests only: while true, an update does not set a configured stop the
    /// entry does not hold yet, as a fault in the table would. A configured
    /// stop already held stays.
    var dropsNewConfiguredStopsForTesting: Bool {
        get { locked { dropsNewConfiguredStops } }
        set { locked { dropsNewConfiguredStops = newValue } }
    }

    /// Empties the table and lets a host attach again. Tests only.
    func resetForTesting() {
        locked {
            attachment = nil
            entries.removeAll()
            fingerprintByAnchor.removeAll()
            order.removeAll()
            protectedNames.removeAll()
            retired.removeAll()
            dropsNewConfiguredStops = false
        }
    }
    #endif
}
