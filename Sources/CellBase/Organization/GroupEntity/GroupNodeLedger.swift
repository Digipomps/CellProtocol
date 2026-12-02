// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

// The node ledger: what one node knows about the groups it hosts that must
// not come from a group's own storage. Which two cells are a group's cells,
// the definition of a group declared or created at runtime, whether a group
// may still be founded, and whether the operator has stopped it.
//
// It is one append-only chain of records. Each record carries the hash of the
// one before it, and the node owner signs the head: the number of records and
// the hash of the last one. Whoever holds the storage and not the node key can
// therefore not add, change, take out or reorder a record. Cutting the chain
// back to an older head the node once signed is only seen when a newer head
// is known from somewhere else (a pinned head, an external anchor, a
// founder's receipt).
//
// Everything in this file is pure: no storage, no resolver, no identity
// vault. The one actor at the end serialises appends for a host.

// MARK: - Record

/// One entry of the node ledger.
///
/// Which fields a record carries follows from its kind, and a record with a
/// field its kind does not have, or without one it must have, is refused:
///
///     kind            definition  hashes  cell UUIDs  reason  expiresAt
///     declared        yes         yes     -           -       -
///     reserved        yes         yes     -           -       yes (10 min at most)
///     cells           -           yes     yes         -       -
///     active          -           yes     -           -       -
///     genesisOpened   -           yes     -           -       yes (24 h at most)
///     stopped         -           -       -           yes     -
///     released, abandoned, resumed: none
///
/// "hashes" are `definitionHash` and `sealHash`, so a record about a group
/// that came from a start-time file is bound to that file's definition too.
public struct GroupLedgerRecord: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        /// The node owner declared a group at runtime. Carries its definition.
        case declared
        /// A creator reserved an anchor and names. Carries the definition.
        case reserved
        /// A reservation ended without cells. The anchor and names are free.
        case released
        /// The group's two cells, by UUID. Written before either serves.
        case cells
        /// Genesis is done and the stored seal is the expected one.
        case active
        /// A creation that did not finish. The anchor is never used again.
        case abandoned
        /// The node owner lets the group be founded until `expiresAt`.
        case genesisOpened
        case stopped
        case resumed

        /// Kinds that carry `definitionHash` and `sealHash`.
        var carriesHashes: Bool {
            switch self {
            case .declared, .reserved, .cells, .active, .genesisOpened: return true
            case .released, .abandoned, .stopped, .resumed: return false
            }
        }
    }

    /// Counts from 1.
    public let sequence: UInt64
    /// The hash of the record before this one; `GroupLedger.originHash` for
    /// the first.
    public let previousRecordHash: Data
    public let anchor: GroupAnchor
    public let kind: Kind
    /// The canonical definition file bytes.
    public let definition: Data?
    public let definitionHash: Data?
    public let sealHash: Data?
    public let groupCellUUID: String?
    public let vaultCellUUID: String?
    /// Who asked for it: the creator on `reserved`, otherwise the node owner.
    /// The record is not signed by this key; the head is signed by the node.
    public let actor: IdentityPublicKeyDescriptor
    public let reason: String?
    /// ISO 8601.
    public let expiresAt: String?
    /// ISO 8601.
    public let createdAt: String

    public init(
        sequence: UInt64,
        previousRecordHash: Data,
        anchor: GroupAnchor,
        kind: Kind,
        definition: Data? = nil,
        definitionHash: Data? = nil,
        sealHash: Data? = nil,
        groupCellUUID: String? = nil,
        vaultCellUUID: String? = nil,
        actor: IdentityPublicKeyDescriptor,
        reason: String? = nil,
        expiresAt: String? = nil,
        createdAt: String
    ) {
        self.sequence = sequence
        self.previousRecordHash = previousRecordHash
        self.anchor = anchor
        self.kind = kind
        self.definition = definition
        self.definitionHash = definitionHash
        self.sealHash = sealHash
        self.groupCellUUID = groupCellUUID
        self.vaultCellUUID = vaultCellUUID
        self.actor = actor
        self.reason = reason
        self.expiresAt = expiresAt
        self.createdAt = createdAt
    }

    public static let hashDomainSeparator = "haven.group.ledger-record.v1\n"
    public static let hashLength = 32
    /// A reservation lasts at most this long.
    public static let maximumReservation: TimeInterval = 10 * 60
    /// A genesis window opened in the ledger lasts at most this long.
    public static let maximumGenesisWindow: TimeInterval = 24 * 60 * 60
    /// In code points, after trimming.
    public static let reasonLengths = 8...512
    public static let maximumCellUUIDLength = 128

    /// The bytes the record hash is the SHA-256 of: a tag and the record's
    /// canonical encoding. A field that is nil is left out.
    public func hashInput() throws -> Data {
        var message = Data(Self.hashDomainSeparator.utf8)
        message.append(try CanonicalPayloadEncoder.data(for: self))
        return message
    }

    public func recordHash() throws -> Data {
        Data(SHA256.hash(data: try hashInput()))
    }

    /// The definition a `declared` or `reserved` record carries, checked
    /// against the record's own anchor and hashes. Throws for other kinds.
    public func recordedDefinition() throws -> GroupDefinition {
        guard kind == .declared || kind == .reserved, let definition else {
            throw GroupLedgerRefusal.malformedRecord
        }
        return try Self.checkedDefinition(
            definition, anchor: anchor, definitionHash: definitionHash, sealHash: sealHash)
    }

    static func checkedDefinition(
        _ data: Data, anchor: GroupAnchor, definitionHash: Data?, sealHash: Data?
    ) throws -> GroupDefinition {
        guard let decoded = try? GroupDefinition.decodeRecorded(data),
              decoded.anchor == anchor,
              (try? decoded.canonicalFileData()) == data,
              let hash = try? decoded.definitionHash(), hash == definitionHash,
              let seal = try? decoded.expectedSealHash(), seal == sealHash else {
            throw GroupLedgerRefusal.malformedRecord
        }
        return decoded
    }

    /// Checks what can be checked on one record alone, on any build: which
    /// fields it has and what they look like. The definition a `declared` or
    /// `reserved` record carries is not read here; see `checkedDefinition`.
    func checkShape() throws {
        guard let created = GroupDefinition.date(createdAt),
              GroupLedgerKeys.isUsable(actor),
              previousRecordHash.count == Self.hashLength else {
            throw GroupLedgerRefusal.malformedRecord
        }
        if kind.carriesHashes {
            guard definitionHash?.count == Self.hashLength, sealHash?.count == Self.hashLength else {
                throw GroupLedgerRefusal.malformedRecord
            }
        } else {
            guard definitionHash == nil, sealHash == nil else { throw GroupLedgerRefusal.malformedRecord }
        }

        let hasDefinition = kind == .declared || kind == .reserved
        let hasCells = kind == .cells
        let hasReason = kind == .stopped
        let window: TimeInterval?
        switch kind {
        case .reserved: window = Self.maximumReservation
        case .genesisOpened: window = Self.maximumGenesisWindow
        case .declared, .released, .cells, .active, .abandoned, .stopped, .resumed: window = nil
        }

        guard (definition != nil) == hasDefinition,
              (groupCellUUID != nil) == hasCells, (vaultCellUUID != nil) == hasCells,
              (reason != nil) == hasReason,
              (expiresAt != nil) == (window != nil) else {
            throw GroupLedgerRefusal.malformedRecord
        }
        if let window {
            guard let expiresAt, let expires = GroupDefinition.date(expiresAt),
                  expires > created, expires.timeIntervalSince(created) <= window else {
                throw GroupLedgerRefusal.malformedRecord
            }
        }
        if hasCells {
            guard let groupCellUUID, let vaultCellUUID,
                  Self.isCellUUID(groupCellUUID), Self.isCellUUID(vaultCellUUID),
                  groupCellUUID.lowercased() != vaultCellUUID.lowercased() else {
                throw GroupLedgerRefusal.malformedRecord
            }
        }
        if hasReason {
            guard let reason, Self.isReason(reason) else { throw GroupLedgerRefusal.malformedRecord }
        }
        if hasDefinition {
            guard let definition, definition.isEmpty == false else { throw GroupLedgerRefusal.malformedRecord }
        }
    }

    var isWellFormed: Bool {
        do {
            try checkShape()
            return true
        } catch {
            return false
        }
    }

    /// ASCII letters, digits and `-`, 1 to 128 of them.
    static func isCellUUID(_ text: String) -> Bool {
        let scalars = text.unicodeScalars
        guard (1...maximumCellUUIDLength).contains(scalars.count) else { return false }
        return scalars.allSatisfy { GroupNameRules.isLetter($0) || GroupNameRules.isDigit($0) || $0 == "-" }
    }

    /// A stop reason: trimmed, 8 to 512 code points, nothing unprintable.
    public static func isReason(_ text: String) -> Bool {
        text == text.trimmingCharacters(in: .whitespacesAndNewlines)
            && reasonLengths.contains(GroupNameRules.length(text))
            && GroupNameRules.hasUnprintableInDisplayText(text) == false
    }
}

enum GroupLedgerKeys {
    /// The same key under the same identity. The display name is a label and
    /// is not compared.
    static func same(_ a: IdentityPublicKeyDescriptor, _ b: IdentityPublicKeyDescriptor) -> Bool {
        a.uuid == b.uuid && a.publicKey == b.publicKey && a.algorithm == b.algorithm && a.curveType == b.curveType
    }

    static func isUsable(_ descriptor: IdentityPublicKeyDescriptor) -> Bool {
        descriptor.uuid.isEmpty == false
            && GroupNameRules.length(descriptor.uuid) <= GroupDefinition.maximumKeyUUIDLength
            && GroupNameRules.hasUnprintable(descriptor.uuid) == false
            && descriptor.publicKey.isEmpty == false
            && descriptor.publicKey.count <= 256
    }
}

// MARK: - Head and verdict

/// The node owner's signature over how long the chain is and where it ends.
public struct GroupLedgerHead: Codable, Equatable, Sendable {
    /// The number of records. 0 for a ledger that holds none.
    public let sequence: UInt64
    /// The hash of the last record; `GroupLedger.originHash` when there is none.
    public let headHash: Data
    public let nodeKey: IdentityPublicKeyDescriptor
    public let signature: Data

    public init(sequence: UInt64, headHash: Data, nodeKey: IdentityPublicKeyDescriptor, signature: Data) {
        self.sequence = sequence
        self.headHash = headHash
        self.nodeKey = nodeKey
        self.signature = signature
    }

    public static let signingDomainSeparator = "haven.group.ledger-head.v1\n"

    /// The bytes the node owner signs: a tag and the canonical head without
    /// its signature.
    public static func signingData(
        sequence: UInt64, headHash: Data, nodeKey: IdentityPublicKeyDescriptor
    ) throws -> Data {
        let unsigned = GroupLedgerHead(sequence: sequence, headHash: headHash, nodeKey: nodeKey, signature: Data())
        var message = Data(signingDomainSeparator.utf8)
        message.append(try CanonicalPayloadEncoder.data(for: unsigned, excludingTopLevelKeys: ["signature"]))
        return message
    }

    public func signingData() throws -> Data {
        try Self.signingData(sequence: sequence, headHash: headHash, nodeKey: nodeKey)
    }

    /// True when the signature is `nodeKey`'s over this head. It says nothing
    /// about whether `nodeKey` is the node's key.
    public func signatureIsValid() -> Bool {
        guard let message = try? signingData() else { return false }
        return IdentityPublicKeySignatureVerifier.verify(
            signature: signature, messageData: message, descriptor: nodeKey)
    }
}

/// What verifying a ledger says. Anything but `valid` refuses every group
/// that depends on the ledger.
public enum GroupLedgerVerdict: String, Codable, Sendable, CaseIterable {
    case valid = "valid"
    /// A record is missing, changed, added or out of order, the head does not
    /// end where the records end, or a known head is not on this chain.
    case brokenChain = "broken_chain"
    case badSignature = "bad_signature"
    /// The ledger ends before a head that is known from elsewhere.
    case sequenceRegression = "sequence_regression"
    /// The head is signed by another key than the node's.
    case unknownNodeKey = "unknown_node_key"
    /// The chain and the signature hold, and a record is one this build does
    /// not take: a field its kind does not have, a step that is not allowed
    /// after the records before it, or a time earlier than the record before
    /// it. A recorded definition this build does not accept is not this: it
    /// refuses its own group only (`GroupLedgerGroup.isUnreadable`).
    case malformedRecord = "malformed_record"
}

/// Why a record is not appended. No case carries text from the record.
public enum GroupLedgerRefusal: String, Error, Equatable, Sendable, CaseIterable {
    case malformedRecord = "malformed_record"
    case anchorAbandoned = "anchor_abandoned"
    case alreadyDeclared = "already_declared"
    case definitionNotForLedger = "definition_not_for_ledger"
    case duplicateCellName = "duplicate_cell_name"
    case duplicateGroupKey = "duplicate_group_key"
    case founderIsGroupIdentity = "founder_is_group_identity"
    case displayNameTaken = "display_name_taken"
    case notReserved = "not_reserved"
    case reservationExpired = "reservation_expired"
    case cellsAlreadyRecorded = "cells_already_recorded"
    case cellUUIDTaken = "cell_uuid_taken"
    case definitionHashDiffers = "definition_hash_differs"
    case genesisClosed = "genesis_closed"
    case cellsNotRecorded = "cells_not_recorded"
    case alreadyActive = "already_active"
    case nothingToAbandon = "nothing_to_abandon"
    case alreadyStopped = "already_stopped"
    case notStopped = "not_stopped"
    /// The record's time is earlier than a record already in the ledger.
    case timeWentBack = "time_went_back"
    /// The ledger holds a definition for this anchor that this build does
    /// not accept, so nothing is founded on it; or, for a new definition,
    /// some anchor holds one, so what names and keys are taken is not known.
    case definitionUnreadable = "definition_unreadable"
}

public enum GroupLedgerError: Error, Equatable, Sendable {
    /// The ledger to extend does not verify. Nothing is appended to it.
    case notValid(GroupLedgerVerdict)
    case refused(GroupLedgerRefusal)
    /// The ledger moved between preparing a record and committing it, or
    /// storage is not at the head the record was built on: someone else
    /// wrote the ledger. The record was not stored.
    case headMoved
    /// The signature offered for the new head is not the node key's.
    case signatureRefused
    /// A write of the ledger failed earlier. What storage holds is not known,
    /// so nothing more is appended until the ledger is read again.
    case unavailable
    /// Storing the new ledger failed, and whether storage now holds the
    /// record is not known: a write can land and its read-back fail. Nobody
    /// is told the act did not happen before the ledger has been read again
    /// (`GroupLedgerBook.reopen`); at the next start the stored ledger
    /// decides.
    case outcomeUnknown
}

// MARK: - What the records say

/// What the ledger says about one group, after all its records.
public struct GroupLedgerGroup: Equatable, Sendable {
    public struct Declaration: Equatable, Sendable {
        public let kind: GroupLedgerRecord.Kind
        /// nil when the recorded bytes are not a definition this build
        /// accepts with the record's anchor and hashes (a time zone, a
        /// template or a rule this runtime does not have). The group is then
        /// refused, and only it; the hashes are the ones recorded.
        public let definition: GroupDefinition?
        public let definitionHash: Data
        public let sealHash: Data
        /// The creator of a reservation, or the node owner.
        public let actor: IdentityPublicKeyDescriptor
        /// ISO 8601; only on a reservation.
        public let expiresAt: String?
        public let sequence: UInt64
    }

    public struct Cells: Equatable, Sendable {
        public let groupCellUUID: String
        public let vaultCellUUID: String
        public let definitionHash: Data
        public let sealHash: Data
        public let sequence: UInt64
    }

    public struct GenesisWindow: Equatable, Sendable {
        public let definitionHash: Data
        public let expiresAt: String

        public func isOpen(now: Date) -> Bool {
            guard let until = GroupDefinition.date(expiresAt) else { return false }
            return now < until
        }
    }

    public struct Stop: Equatable, Sendable {
        public let reason: String
        public let at: String
        public let sequence: UInt64
    }

    public let anchor: GroupAnchor
    /// The definition the ledger holds for the group. nil for a group whose
    /// definition comes from a start-time file, and after a release.
    public internal(set) var declaration: Declaration?
    public internal(set) var cells: Cells?
    /// The window opened last. Whether it is still open depends on the time.
    public internal(set) var genesisWindow: GenesisWindow?
    public internal(set) var isActive = false
    public internal(set) var isAbandoned = false
    /// Set while the last of the group's stop and resume records is a stop.
    public internal(set) var stop: Stop?

    init(anchor: GroupAnchor) {
        self.anchor = anchor
    }

    /// True while the ledger holds a definition for the anchor, so that its
    /// anchor, names and keys are taken: a reservation, a declared group, and
    /// an abandoned creation too. It says nothing about a creator's limit;
    /// see `countsAgainstCreatorLimit(now:)`.
    public var holdsNames: Bool { declaration != nil }

    /// True when the ledger holds a definition for the anchor that this
    /// build does not accept. The group refuses; it can still be stopped,
    /// resumed, released or abandoned.
    public var isUnreadable: Bool { declaration != nil && declaration?.definition == nil }

    /// Who created the group from the surface: the actor of its `reserved`
    /// record. nil for a declared group and for one from a start-time file.
    public var creator: IdentityPublicKeyDescriptor? {
        declaration?.kind == .reserved ? declaration?.actor : nil
    }

    /// A reservation without cells whose time has not run out. A creator
    /// holds at most one.
    public func isOpenReservation(now: Date) -> Bool {
        guard isAbandoned == false, cells == nil, let declaration, declaration.kind == .reserved,
              let expiresAt = declaration.expiresAt, let until = GroupDefinition.date(expiresAt) else {
            return false
        }
        return now < until
    }

    /// True for what counts against `creator`'s number of groups: an open
    /// reservation, and a created group that has its cells. An abandoned
    /// creation and a reservation that ran out do not count, although their
    /// names stay taken until released.
    public func countsAgainstCreatorLimit(now: Date) -> Bool {
        guard isAbandoned == false, declaration?.kind == .reserved else { return false }
        return cells != nil || isOpenReservation(now: now)
    }
}

/// Replays records in order and says which next record is allowed.
struct GroupLedgerReplay: Equatable, Sendable {
    private(set) var groups: [GroupAnchor: GroupLedgerGroup] = [:]
    private(set) var order: [GroupAnchor] = []
    private var cellUUIDs: Set<String> = []
    // What live and abandoned definitions hold, so that a new definition is
    // compared with all of them without reading each one again.
    private var cellNames: [String: GroupAnchor] = [:]
    private var displayNames: [String: GroupAnchor] = [:]
    private var groupKeyUUIDs: [String: GroupAnchor] = [:]
    private var groupKeys: [Data: GroupAnchor] = [:]
    private var founderUUIDs: [String: Int] = [:]
    private var founderKeys: [Data: Int] = [:]
    /// Anchors whose recorded definition this build does not accept and that
    /// have not been released. What names and keys they hold is not known.
    private(set) var unreadableHolders = 0
    /// The latest time on any record so far.
    private(set) var latest: Date?

    private func conflict(of definition: GroupDefinition) -> GroupLedgerRefusal? {
        if definition.names.foldedNames.contains(where: { cellNames[$0] != nil }) {
            return .duplicateCellName
        }
        let own = [definition.cellOwnerKey, definition.custodianKey]
        if own.contains(where: { groupKeyUUIDs[$0.uuid] != nil || groupKeys[$0.publicKey] != nil }) {
            return .duplicateGroupKey
        }
        if own.contains(where: { founderUUIDs[$0.uuid] != nil || founderKeys[$0.publicKey] != nil })
            || definition.founders.contains(where: { groupKeyUUIDs[$0.uuid] != nil || groupKeys[$0.publicKey] != nil }) {
            return .founderIsGroupIdentity
        }
        if displayNames[definition.foldedDisplayName] != nil {
            return .displayNameTaken
        }
        return nil
    }

    private mutating func hold(_ definition: GroupDefinition) {
        let anchor = definition.anchor
        for name in definition.names.foldedNames { cellNames[name] = anchor }
        displayNames[definition.foldedDisplayName] = anchor
        for key in [definition.cellOwnerKey, definition.custodianKey] {
            groupKeyUUIDs[key.uuid] = anchor
            groupKeys[key.publicKey] = anchor
        }
        for founder in definition.founders {
            founderUUIDs[founder.uuid, default: 0] += 1
            founderKeys[founder.publicKey, default: 0] += 1
        }
    }

    private mutating func letGo(_ definition: GroupDefinition) {
        for name in definition.names.foldedNames { cellNames[name] = nil }
        displayNames[definition.foldedDisplayName] = nil
        for key in [definition.cellOwnerKey, definition.custodianKey] {
            groupKeyUUIDs[key.uuid] = nil
            groupKeys[key.publicKey] = nil
        }
        for founder in definition.founders {
            let byUUID = founderUUIDs[founder.uuid] ?? 1
            founderUUIDs[founder.uuid] = byUUID > 1 ? byUUID - 1 : nil
            let byKey = founderKeys[founder.publicKey] ?? 1
            founderKeys[founder.publicKey] = byKey > 1 ? byKey - 1 : nil
        }
    }

    /// Takes one record, or throws why it may not follow the ones before it.
    /// The record's place in the chain is not checked here.
    ///
    /// `appending` is true for a record about to be written and false for
    /// one read back from a ledger. A record read back was allowed when it
    /// was written, and its bytes are bound by the chain; a definition in it
    /// that this build no longer accepts leaves its own group unreadable and
    /// the rest of the ledger as it is. A new record is held to everything.
    mutating func apply(_ record: GroupLedgerRecord, appending: Bool) throws {
        try record.checkShape()
        guard let created = GroupDefinition.date(record.createdAt) else {
            throw GroupLedgerRefusal.malformedRecord
        }
        // Time never moves back along the chain, so a window or a
        // reservation that has run out stays run out whatever clock the
        // next appender has.
        if let latest, created < latest { throw GroupLedgerRefusal.timeWentBack }
        var group = groups[record.anchor] ?? GroupLedgerGroup(anchor: record.anchor)
        guard group.isAbandoned == false else { throw GroupLedgerRefusal.anchorAbandoned }
        if appending, group.isUnreadable {
            switch record.kind {
            case .declared, .reserved, .cells, .active, .genesisOpened:
                throw GroupLedgerRefusal.definitionUnreadable
            case .released, .abandoned, .stopped, .resumed:
                break
            }
        }

        switch record.kind {
        case .declared, .reserved:
            guard let bytes = record.definition, let definitionHash = record.definitionHash,
                  let sealHash = record.sealHash else {
                throw GroupLedgerRefusal.malformedRecord
            }
            // An anchor that already has a definition or cells in the ledger
            // (cells of a group from a start-time file too) is not declared
            // over.
            guard group.declaration == nil, group.cells == nil else {
                throw GroupLedgerRefusal.alreadyDeclared
            }
            let definition = try? GroupLedgerRecord.checkedDefinition(
                bytes, anchor: record.anchor, definitionHash: definitionHash, sealHash: sealHash)
            if let definition {
                // While an unreadable definition holds names nobody can
                // read, no new one is taken.
                if appending, unreadableHolders > 0 { throw GroupLedgerRefusal.definitionUnreadable }
                if let conflict = conflict(of: definition) { throw conflict }
                hold(definition)
            } else {
                if appending { throw GroupLedgerRefusal.malformedRecord }
                unreadableHolders += 1
            }
            group.declaration = GroupLedgerGroup.Declaration(
                kind: record.kind, definition: definition, definitionHash: definitionHash, sealHash: sealHash,
                actor: record.actor, expiresAt: record.expiresAt, sequence: record.sequence)
            // A window opened for an earlier definition under this anchor
            // does not carry over, and a reservation never has one: it is
            // founded by its creator's confirmation, not by a start.
            if record.kind == .reserved || group.genesisWindow?.definitionHash != definitionHash {
                group.genesisWindow = nil
            }

        case .released:
            guard let declaration = group.declaration, declaration.kind == .reserved, group.cells == nil else {
                throw GroupLedgerRefusal.notReserved
            }
            if let definition = declaration.definition {
                letGo(definition)
            } else {
                unreadableHolders -= 1
            }
            group.declaration = nil
            group.genesisWindow = nil

        case .cells:
            guard let groupCellUUID = record.groupCellUUID, let vaultCellUUID = record.vaultCellUUID,
                  let definitionHash = record.definitionHash, let sealHash = record.sealHash else {
                throw GroupLedgerRefusal.malformedRecord
            }
            guard group.cells == nil else { throw GroupLedgerRefusal.cellsAlreadyRecorded }
            if let declaration = group.declaration {
                guard declaration.definitionHash == definitionHash, declaration.sealHash == sealHash else {
                    throw GroupLedgerRefusal.definitionHashDiffers
                }
                switch declaration.kind {
                case .reserved:
                    guard let expiresAt = declaration.expiresAt, let until = GroupDefinition.date(expiresAt),
                          created < until else {
                        throw GroupLedgerRefusal.reservationExpired
                    }
                default:
                    // A declared group is founded inside a window the node
                    // owner opened for this definition.
                    guard let window = group.genesisWindow, window.definitionHash == definitionHash,
                          window.isOpen(now: created) else {
                        throw GroupLedgerRefusal.genesisClosed
                    }
                }
            } else if let window = group.genesisWindow, window.isOpen(now: created) {
                // A group from a start-time file: its own file may hold the
                // window, which the ledger cannot see. A window that is open
                // in the ledger must at least be for the same definition;
                // one that has run out says nothing. `GroupStartPlan` gives
                // `genesis` by the same rule.
                guard window.definitionHash == definitionHash else {
                    throw GroupLedgerRefusal.definitionHashDiffers
                }
            }
            let uuids = [groupCellUUID.lowercased(), vaultCellUUID.lowercased()]
            guard uuids.allSatisfy({ cellUUIDs.contains($0) == false }) else {
                throw GroupLedgerRefusal.cellUUIDTaken
            }
            cellUUIDs.formUnion(uuids)
            group.cells = GroupLedgerGroup.Cells(
                groupCellUUID: groupCellUUID, vaultCellUUID: vaultCellUUID,
                definitionHash: definitionHash, sealHash: sealHash, sequence: record.sequence)

        case .active:
            guard let cells = group.cells else { throw GroupLedgerRefusal.cellsNotRecorded }
            guard group.isActive == false else { throw GroupLedgerRefusal.alreadyActive }
            guard cells.definitionHash == record.definitionHash, cells.sealHash == record.sealHash else {
                throw GroupLedgerRefusal.definitionHashDiffers
            }
            group.isActive = true

        case .abandoned:
            guard group.isActive == false else { throw GroupLedgerRefusal.alreadyActive }
            guard group.declaration != nil || group.cells != nil else {
                throw GroupLedgerRefusal.nothingToAbandon
            }
            // The definition stays held: its names and keys are not reused.
            group.isAbandoned = true
            group.genesisWindow = nil

        case .genesisOpened:
            guard let definitionHash = record.definitionHash, let expiresAt = record.expiresAt else {
                throw GroupLedgerRefusal.malformedRecord
            }
            guard group.cells == nil else { throw GroupLedgerRefusal.cellsAlreadyRecorded }
            if let declaration = group.declaration {
                // A reservation is founded by its creator's confirmation, not
                // through a window.
                guard declaration.kind == .declared else { throw GroupLedgerRefusal.alreadyDeclared }
                guard declaration.definitionHash == definitionHash, declaration.sealHash == record.sealHash else {
                    throw GroupLedgerRefusal.definitionHashDiffers
                }
            }
            group.genesisWindow = GroupLedgerGroup.GenesisWindow(definitionHash: definitionHash, expiresAt: expiresAt)

        case .stopped:
            guard let reason = record.reason else { throw GroupLedgerRefusal.malformedRecord }
            guard group.stop == nil else { throw GroupLedgerRefusal.alreadyStopped }
            group.stop = GroupLedgerGroup.Stop(reason: reason, at: record.createdAt, sequence: record.sequence)

        case .resumed:
            guard group.stop != nil else { throw GroupLedgerRefusal.notStopped }
            group.stop = nil
        }

        if groups[record.anchor] == nil { order.append(record.anchor) }
        groups[record.anchor] = group
        latest = created
    }
}

/// A ledger that has been verified. There is no other way to get one, so
/// nothing reads a group out of records that were not checked.
public struct GroupLedgerView: Equatable, Sendable {
    public let records: [GroupLedgerRecord]
    public let head: GroupLedgerHead
    let replay: GroupLedgerReplay

    /// Every anchor the ledger has a record for, in the order they first
    /// appear. A host protects the cell names of all of them.
    public var anchors: [GroupAnchor] { replay.order }

    public func group(_ anchor: GroupAnchor) -> GroupLedgerGroup? { replay.groups[anchor] }

    public var groups: [GroupLedgerGroup] { replay.order.compactMap { replay.groups[$0] } }

    /// Verifies and reads in one pass.
    static func verifying(
        records: [GroupLedgerRecord],
        head: GroupLedgerHead,
        nodeKey: IdentityPublicKeyDescriptor,
        knownHeads: [GroupLedgerHead]
    ) -> (verdict: GroupLedgerVerdict, view: GroupLedgerView?) {
        guard GroupLedgerKeys.isUsable(nodeKey), GroupLedgerKeys.same(head.nodeKey, nodeKey) else {
            return (.unknownNodeKey, nil)
        }
        guard head.signatureIsValid() else { return (.badSignature, nil) }

        // The chain: counted from 1, each record on the hash of the one
        // before it, ending where the signed head says.
        guard head.sequence == UInt64(records.count) else { return (.brokenChain, nil) }
        var hashes: [Data] = [GroupLedger.originHash]
        hashes.reserveCapacity(records.count + 1)
        for (index, record) in records.enumerated() {
            guard record.sequence == UInt64(index) + 1,
                  record.previousRecordHash == hashes[index],
                  let hash = try? record.recordHash() else {
                return (.brokenChain, nil)
            }
            hashes.append(hash)
        }
        guard hashes[records.count] == head.headHash else { return (.brokenChain, nil) }

        var replay = GroupLedgerReplay()
        for record in records {
            do {
                try replay.apply(record, appending: false)
            } catch {
                return (.malformedRecord, nil)
            }
        }

        // Heads known from elsewhere: the ledger must contain each of them.
        // One that is not the node's is not skipped; it refuses.
        for known in knownHeads {
            guard GroupLedgerKeys.same(known.nodeKey, nodeKey) else { return (.unknownNodeKey, nil) }
            guard known.signatureIsValid() else { return (.badSignature, nil) }
            guard known.sequence <= head.sequence else { return (.sequenceRegression, nil) }
            guard hashes[Int(known.sequence)] == known.headHash else { return (.brokenChain, nil) }
        }
        return (.valid, GroupLedgerView(records: records, head: head, replay: replay))
    }
}

/// Verifies a ledger against the node owner's public key. `nodeKey` comes
/// from the host's identity vault, never from where the ledger is stored.
///
/// `knownHeads` are heads this node signed that are known from outside the
/// ledger's own storage: the one pinned in the node anchor store, the latest
/// one published to an external anchor. A ledger that ends before one of them
/// has been cut back (`sequenceRegression`); one that does not contain it has
/// been replaced (`brokenChain`).
public func verifyGroupLedger(
    records: [GroupLedgerRecord],
    head: GroupLedgerHead,
    nodeKey: IdentityPublicKeyDescriptor,
    knownHeads: [GroupLedgerHead] = []
) -> GroupLedgerVerdict {
    GroupLedgerView.verifying(records: records, head: head, nodeKey: nodeKey, knownHeads: knownHeads).verdict
}

// MARK: - The ledger as a value

/// What is appended. The ledger fills in the sequence, the previous hash and
/// the time.
public enum GroupLedgerEntry: Equatable, Sendable {
    /// A definition anchored in the ledger (`trust == .nodeLedger`).
    case declared(GroupDefinition)
    /// As `declared`, held for `GroupLedgerRecord.maximumReservation`.
    case reserved(GroupDefinition)
    case released(GroupAnchor)
    case cells(of: GroupDefinition, groupCellUUID: String, vaultCellUUID: String)
    case active(GroupDefinition)
    case abandoned(GroupAnchor)
    /// Lets the group be founded for `GroupLedgerRecord.maximumGenesisWindow`.
    case genesisOpened(for: GroupDefinition)
    case stopped(GroupAnchor, reason: String)
    case resumed(GroupAnchor)
}

/// A record that is allowed next, and the bytes the node owner signs to make
/// it the head.
public struct GroupLedgerAppend: Equatable, Sendable {
    public let record: GroupLedgerRecord
    public let headHash: Data
    public let nodeKey: IdentityPublicKeyDescriptor
    public let signingData: Data
}

/// Records and the head over them, as stored. Holding one says nothing about
/// whether it verifies: read it with `read(nodeKey:knownHeads:)`.
public struct GroupLedger: Codable, Equatable, Sendable {
    public let records: [GroupLedgerRecord]
    public let head: GroupLedgerHead

    public init(records: [GroupLedgerRecord], head: GroupLedgerHead) {
        self.records = records
        self.head = head
    }

    public static let originDomainSeparator = "haven.group.ledger-origin.v1\n"
    /// What the first record carries as its previous hash, and what the head
    /// of a ledger without records ends on.
    public static let originHash = Data(SHA256.hash(data: Data(originDomainSeparator.utf8)))

    /// The bytes a node owner signs to start a ledger that holds nothing.
    public static func emptySigningData(nodeKey: IdentityPublicKeyDescriptor) throws -> Data {
        try GroupLedgerHead.signingData(sequence: 0, headHash: originHash, nodeKey: nodeKey)
    }

    /// A ledger that holds nothing, under the node owner's signature. Making
    /// one is an act of the host on a node that has never had a ledger; a
    /// ledger that cannot be read is never replaced by one.
    public static func empty(nodeKey: IdentityPublicKeyDescriptor, signature: Data) throws -> GroupLedger {
        let head = GroupLedgerHead(sequence: 0, headHash: originHash, nodeKey: nodeKey, signature: signature)
        guard GroupLedgerKeys.isUsable(nodeKey), head.signatureIsValid() else {
            throw GroupLedgerError.signatureRefused
        }
        return GroupLedger(records: [], head: head)
    }

    public func verdict(
        nodeKey: IdentityPublicKeyDescriptor, knownHeads: [GroupLedgerHead] = []
    ) -> GroupLedgerVerdict {
        verifyGroupLedger(records: records, head: head, nodeKey: nodeKey, knownHeads: knownHeads)
    }

    /// Verifies, and gives what the records say only when they verify.
    public func read(
        nodeKey: IdentityPublicKeyDescriptor, knownHeads: [GroupLedgerHead] = []
    ) -> GroupLedgerReading {
        let result = GroupLedgerView.verifying(records: records, head: head, nodeKey: nodeKey, knownHeads: knownHeads)
        if let view = result.view, result.verdict == .valid {
            return .verified(view)
        }
        return .invalid(result.verdict == .valid ? .brokenChain : result.verdict)
    }

    /// Builds the next record and checks that it may follow. Refuses to
    /// extend a ledger that does not verify.
    public func prepare(
        _ entry: GroupLedgerEntry,
        actor: IdentityPublicKeyDescriptor,
        nodeKey: IdentityPublicKeyDescriptor,
        knownHeads: [GroupLedgerHead] = [],
        now: Date
    ) throws -> GroupLedgerAppend {
        let checked = GroupLedgerView.verifying(records: records, head: head, nodeKey: nodeKey, knownHeads: knownHeads)
        guard let view = checked.view, checked.verdict == .valid else {
            throw GroupLedgerError.notValid(checked.verdict == .valid ? .brokenChain : checked.verdict)
        }
        return try Self.prepare(entry, after: view, actor: actor, now: now).append
    }

    /// The prepared record, and what the ledger says once it is on.
    static func prepare(
        _ entry: GroupLedgerEntry,
        after view: GroupLedgerView,
        actor: IdentityPublicKeyDescriptor,
        now: Date
    ) throws -> (append: GroupLedgerAppend, replay: GroupLedgerReplay) {
        let createdAt = IdentityLinkProtocolService.iso8601(now)
        func until(_ window: TimeInterval) -> String {
            // From the written time, which has whole seconds, so that the
            // stored window is never longer than the limit.
            let from = GroupDefinition.date(createdAt) ?? now
            return IdentityLinkProtocolService.iso8601(from.addingTimeInterval(window))
        }
        func record(
            _ anchor: GroupAnchor, _ kind: GroupLedgerRecord.Kind,
            definition: Data? = nil, hashesOf hashed: GroupDefinition? = nil,
            groupCellUUID: String? = nil, vaultCellUUID: String? = nil,
            reason: String? = nil, expiresAt: String? = nil
        ) throws -> GroupLedgerRecord {
            GroupLedgerRecord(
                sequence: view.head.sequence + 1, previousRecordHash: view.head.headHash,
                anchor: anchor, kind: kind, definition: definition,
                definitionHash: try hashed?.definitionHash(), sealHash: try hashed?.expectedSealHash(),
                groupCellUUID: groupCellUUID, vaultCellUUID: vaultCellUUID,
                actor: actor, reason: reason, expiresAt: expiresAt, createdAt: createdAt)
        }

        // A definition of the ledger tier is founded only on the record that
        // put it in the ledger. Without one (never declared, or released)
        // the anchor would look like a group from a start-time file, whose
        // window the ledger cannot see, and its cells would be recorded for
        // a definition no record holds.
        func requireDeclared(_ definition: GroupDefinition) throws {
            guard definition.trust == .nodeLedger else { return }
            guard view.group(definition.anchor)?.declaration != nil else {
                throw GroupLedgerRefusal.notReserved
            }
        }

        let next: GroupLedgerRecord
        var replay = view.replay
        do {
            switch entry {
            case .declared(let definition), .reserved(let definition):
                guard definition.trust == .nodeLedger else {
                    throw GroupLedgerRefusal.definitionNotForLedger
                }
                if case .reserved = entry {
                    next = try record(definition.anchor, .reserved, definition: try definition.canonicalFileData(),
                                      hashesOf: definition, expiresAt: until(GroupLedgerRecord.maximumReservation))
                } else {
                    next = try record(definition.anchor, .declared, definition: try definition.canonicalFileData(),
                                      hashesOf: definition)
                }
            case .released(let anchor):
                next = try record(anchor, .released)
            case .cells(let definition, let groupCellUUID, let vaultCellUUID):
                try requireDeclared(definition)
                next = try record(definition.anchor, .cells, hashesOf: definition,
                                  groupCellUUID: groupCellUUID, vaultCellUUID: vaultCellUUID)
            case .active(let definition):
                try requireDeclared(definition)
                next = try record(definition.anchor, .active, hashesOf: definition)
            case .abandoned(let anchor):
                next = try record(anchor, .abandoned)
            case .genesisOpened(let definition):
                try requireDeclared(definition)
                next = try record(definition.anchor, .genesisOpened, hashesOf: definition,
                                  expiresAt: until(GroupLedgerRecord.maximumGenesisWindow))
            case .stopped(let anchor, let reason):
                next = try record(anchor, .stopped, reason: reason)
            case .resumed(let anchor):
                next = try record(anchor, .resumed)
            }
            try replay.apply(next, appending: true)
        } catch let refusal as GroupLedgerRefusal {
            throw GroupLedgerError.refused(refusal)
        } catch {
            throw GroupLedgerError.refused(.malformedRecord)
        }

        guard let headHash = try? next.recordHash(),
              let signingData = try? GroupLedgerHead.signingData(
                sequence: next.sequence, headHash: headHash, nodeKey: view.head.nodeKey) else {
            throw GroupLedgerError.refused(.malformedRecord)
        }
        return (GroupLedgerAppend(record: next, headHash: headHash, nodeKey: view.head.nodeKey, signingData: signingData),
                replay)
    }

    /// The ledger with the prepared record on it, under the new head. The
    /// signature is checked against the node key before anything is taken.
    public func committing(_ append: GroupLedgerAppend, signature: Data) throws -> GroupLedger {
        guard append.record.sequence == head.sequence + 1,
              append.record.previousRecordHash == head.headHash,
              GroupLedgerKeys.same(append.nodeKey, head.nodeKey) else {
            throw GroupLedgerError.headMoved
        }
        let next = GroupLedgerHead(
            sequence: append.record.sequence, headHash: append.headHash, nodeKey: head.nodeKey, signature: signature)
        guard (try? append.record.recordHash()) == append.headHash, next.signatureIsValid() else {
            throw GroupLedgerError.signatureRefused
        }
        return GroupLedger(records: records + [append.record], head: next)
    }
}

// MARK: - Reading a ledger at start

/// What a host found where the ledger is kept.
public enum GroupLedgerLookup: Equatable, Sendable {
    case found(GroupLedger)
    /// Storage answered, and holds no ledger.
    case none
    /// Storage did not answer, or what it holds cannot be decoded.
    case unavailable
}

/// A ledger as far as it can be relied on.
public enum GroupLedgerReading: Equatable, Sendable {
    case verified(GroupLedgerView)
    /// No ledger is stored and no head is known from elsewhere. This is not
    /// an empty ledger: a host makes one on purpose with `GroupLedger.empty`.
    case absent
    case unavailable
    case invalid(GroupLedgerVerdict)

    /// A missing ledger while a head is known is a ledger that was taken
    /// away, and is `invalid(.sequenceRegression)`.
    public init(
        _ lookup: GroupLedgerLookup,
        nodeKey: IdentityPublicKeyDescriptor,
        knownHeads: [GroupLedgerHead] = []
    ) {
        switch lookup {
        case .found(let ledger):
            self = ledger.read(nodeKey: nodeKey, knownHeads: knownHeads)
        case .none:
            self = knownHeads.isEmpty ? .absent : .invalid(.sequenceRegression)
        case .unavailable:
            self = .unavailable
        }
    }

    /// The code every group that depends on the ledger answers with, or nil
    /// when the ledger verifies.
    public var refusal: GroupEntityRefusal? {
        switch self {
        case .verified: return nil
        case .absent, .unavailable: return .ledgerUnavailable
        case .invalid: return .ledgerInvalid
        }
    }
}

/// Whether storage holds a cell the ledger has recorded.
public enum GroupStoredCell: Equatable, Sendable {
    case present
    case missing
    /// Storage did not answer.
    case unavailable
}

/// What a host does with one group at start, from the definition and the
/// ledger alone.
public struct GroupStartPlan: Equatable, Sendable {
    public enum Step: Equatable, Sendable {
        /// The cells exist: restore exactly these two. A cell that storage
        /// does not hold refuses; it is never built again.
        case restore(groupCellUUID: String, vaultCellUUID: String)
        /// The cells have never existed on this node and the group may be
        /// founded: record new cells in the ledger, then build them.
        case genesis
        /// The cells have never existed on this node and no window is open.
        /// Nothing is built.
        case notFounded
        case refuse(GroupEntityRefusal)
    }

    public let step: Step
    /// The group starts stopped, whatever its vault cell's file says.
    public let stop: GroupLedgerGroup.Stop?

    public init(step: Step, stop: GroupLedgerGroup.Stop? = nil) {
        self.step = step
        self.stop = stop
    }

    /// Decides from the definition, the ledger and the time.
    ///
    /// - A ledger that is unavailable, absent or invalid refuses. It is never
    ///   read as a ledger without records.
    /// - A `cells` record always means restore, also while a genesis window
    ///   is open.
    /// - A definition that differs from the one the ledger's records were
    ///   made for refuses `definition_conflict`, and so does one whose
    ///   record in the ledger this build cannot read.
    /// - `genesis` is given exactly where the ledger takes the `cells`
    ///   record at the same time: a declared group needs a window open in
    ///   the ledger for this definition, whatever a file says; a reservation
    ///   is founded by its creator's confirmation and never by a start; a
    ///   group the ledger holds no definition for is founded in its file's
    ///   window, unless a window is open in the ledger for another
    ///   definition under the anchor.
    public init(definition: GroupDefinition, ledger: GroupLedgerReading, now: Date) {
        guard case .verified(let view) = ledger else {
            self.init(step: .refuse(ledger.refusal ?? .ledgerUnavailable))
            return
        }
        guard let hash = try? definition.definitionHash(), let sealHash = try? definition.expectedSealHash() else {
            self.init(step: .refuse(.definitionConflict))
            return
        }
        let group = view.group(definition.anchor)
        let stop = group?.stop

        if group?.isAbandoned == true {
            self.init(step: .refuse(.definitionConflict), stop: stop)
            return
        }
        if let declaration = group?.declaration {
            guard declaration.definition != nil,
                  declaration.definitionHash == hash, declaration.sealHash == sealHash else {
                self.init(step: .refuse(.definitionConflict), stop: stop)
                return
            }
        } else if definition.trust == .nodeLedger {
            // A ledger definition the ledger does not hold.
            self.init(step: .refuse(.notRegistered), stop: stop)
            return
        }
        if let cells = group?.cells {
            guard cells.definitionHash == hash, cells.sealHash == sealHash else {
                self.init(step: .refuse(.definitionConflict), stop: stop)
                return
            }
            self.init(step: .restore(groupCellUUID: cells.groupCellUUID, vaultCellUUID: cells.vaultCellUUID), stop: stop)
            return
        }

        let window = group?.genesisWindow.flatMap { $0.isOpen(now: now) ? $0 : nil }
        let open: Bool
        switch group?.declaration?.kind {
        case .reserved?:
            open = false
        case .some:
            open = window?.definitionHash == hash
        case nil:
            if let window {
                open = window.definitionHash == hash
            } else {
                open = definition.genesisIsOpen(now: now)
            }
        }
        self.init(step: open ? .genesis : .notFounded, stop: stop)
    }

    /// The refusal the plan gives once storage has been asked for the two
    /// recorded cells, or nil when the step can go ahead. A recorded cell
    /// that is gone is `storage_missing`: the group is not founded again.
    public func refusal(groupCell: GroupStoredCell, vaultCell: GroupStoredCell) -> GroupEntityRefusal? {
        switch step {
        case .refuse(let refusal):
            return refusal
        case .genesis, .notFounded:
            return nil
        case .restore:
            if groupCell == .missing || vaultCell == .missing { return .storageMissing }
            if groupCell == .unavailable || vaultCell == .unavailable { return .cellStorageUnavailable }
            return nil
        }
    }
}

// MARK: - Receipt

/// What a founder keeps from the founding: the seal, the ledger record that
/// made the group active, and the head the node signed over it.
public struct GroupFoundingReceipt: Codable, Equatable, Sendable {
    public let seal: OrganizationGenesisSeal
    public let record: GroupLedgerRecord
    public let head: GroupLedgerHead

    public init(seal: OrganizationGenesisSeal, record: GroupLedgerRecord, head: GroupLedgerHead) {
        self.seal = seal
        self.record = record
        self.head = head
    }

    /// True when the receipt holds together on its own: the head is signed
    /// by `nodeKey` and ends on the record, and the record is the `active`
    /// record of the sealed group.
    public func isIssued(by nodeKey: IdentityPublicKeyDescriptor) -> Bool {
        guard GroupLedgerKeys.same(head.nodeKey, nodeKey), head.signatureIsValid(),
              record.kind == .active,
              record.isWellFormed,
              record.sequence == head.sequence,
              (try? record.recordHash()) == head.headHash,
              record.anchor.id == seal.anchorID,
              let sealHash = try? seal.sealHash(), sealHash == record.sealHash else {
            return false
        }
        return true
    }
}

public enum GroupReceiptVerdict: String, Codable, Sendable, CaseIterable {
    /// The ledger holds the receipt's record where the receipt says.
    case valid
    /// The node signed the receipt, and the ledger holds another record
    /// there: the ledger was replaced.
    case mismatch
    /// The node signed the receipt, and the ledger ends before it: the
    /// ledger was cut back.
    case truncated
    /// The receipt does not hold together or is not this node's. It says
    /// nothing about the ledger.
    case invalid
}

extension GroupLedgerView {
    /// Holds a founder's receipt against this ledger.
    public func verdict(on receipt: GroupFoundingReceipt) -> GroupReceiptVerdict {
        guard receipt.isIssued(by: head.nodeKey), receipt.record.sequence >= 1 else { return .invalid }
        guard receipt.head.sequence <= head.sequence else { return .truncated }
        return records[Int(receipt.record.sequence) - 1] == receipt.record ? .valid : .mismatch
    }

    /// The receipt for a group whose last record is its `active` record at
    /// the head, or nil. On a node where other appends may follow at once,
    /// take the receipt from what the append returned instead
    /// (`GroupLedgerAppended.receipt(for:)`): that head is the one signed
    /// over the record, whatever came after.
    public func receipt(for seal: OrganizationGenesisSeal) -> GroupFoundingReceipt? {
        guard let last = records.last else { return nil }
        let receipt = GroupFoundingReceipt(seal: seal, record: last, head: head)
        return receipt.isIssued(by: head.nodeKey) ? receipt : nil
    }
}

// MARK: - One writer

/// What an append gave: the record, and the head the node owner signed over
/// it. No later append changes either.
public struct GroupLedgerAppended: Equatable, Sendable {
    public let record: GroupLedgerRecord
    public let head: GroupLedgerHead

    /// The founder's receipt, when the record is the `active` record of the
    /// sealed group. nil otherwise.
    public func receipt(for seal: OrganizationGenesisSeal) -> GroupFoundingReceipt? {
        let receipt = GroupFoundingReceipt(seal: seal, record: record, head: head)
        return receipt.isIssued(by: head.nodeKey) ? receipt : nil
    }
}

/// Holds a node's ledger and appends to it one record at a time, so that two
/// appends never share a sequence. A record takes effect only after the new
/// ledger has been stored.
///
/// One book serialises its own appends. A second book on the same stored
/// ledger (a second host, a second process) is kept out by the store: it is
/// told which head the new ledger replaces and must refuse when storage is
/// not at that head.
public actor GroupLedgerBook {
    /// Signs with the node owner's key.
    public typealias Signer = @Sendable (Data) async throws -> Data
    /// Stores `ledger` in place of the ledger whose head is `replacing`,
    /// and only in place of that one: compare and swap. Throws
    /// `GroupLedgerError.headMoved` when storage is at another head and
    /// nothing was written. Throws anything else unless what was stored was
    /// read back; the book then takes the outcome as unknown.
    public typealias Store = @Sendable (_ ledger: GroupLedger, _ replacing: GroupLedgerHead) async throws -> Void

    private var ledger: GroupLedger
    private var view: GroupLedgerView
    private var writeFailed = false
    private let nodeKey: IdentityPublicKeyDescriptor
    private let sign: Signer
    private let store: Store
    private let reload: Reload?
    private let gate = GroupMutationGate()

    /// Reads the ledger the store holds now, as the store itself last
    /// confirmed it, or nil when it cannot say.
    public typealias Reload = @Sendable () async -> GroupLedger?

    /// Opens a ledger that verifies. Throws `notValid` for one that does not.
    ///
    /// - Parameter reload: When given, a failed write is followed at once by
    ///   reading what the store holds, as `reopen(on:knownHeads:)` would: a
    ///   ledger that verifies and holds the last head this book stored is
    ///   taken, and the book takes appends again. The failed append still
    ///   throws. Without it, or when what is read does not verify, the book
    ///   stays unavailable until `reopen`.
    public init(
        opening ledger: GroupLedger,
        nodeKey: IdentityPublicKeyDescriptor,
        knownHeads: [GroupLedgerHead] = [],
        sign: @escaping Signer,
        store: @escaping Store,
        reload: Reload? = nil
    ) throws {
        guard case .verified(let view) = ledger.read(nodeKey: nodeKey, knownHeads: knownHeads) else {
            throw GroupLedgerError.notValid(ledger.verdict(nodeKey: nodeKey, knownHeads: knownHeads))
        }
        self.ledger = ledger
        self.view = view
        self.nodeKey = nodeKey
        self.sign = sign
        self.store = store
        self.reload = reload
    }

    /// The ledger as last stored, or `unavailable` after a failed write.
    public var reading: GroupLedgerReading {
        writeFailed ? .unavailable : .verified(view)
    }

    public var current: GroupLedger? {
        writeFailed ? nil : ledger
    }

    /// Appends one record: checks it, has the node owner sign the new head,
    /// stores the ledger, and only then lets the record count.
    ///
    /// `outcomeUnknown` and `headMoved` leave the book unavailable until
    /// `reopen(on:knownHeads:)` has read what storage holds, or until the
    /// book's `reload` has, right after the failed write or at the start of
    /// a later append.
    @discardableResult
    public func append(
        _ entry: GroupLedgerEntry, actor: IdentityPublicKeyDescriptor, now: Date
    ) async throws -> GroupLedgerAppended {
        await gate.acquire()
        do {
            let appended = try await appendHoldingGate(entry, actor: actor, now: now)
            await gate.release()
            return appended
        } catch {
            await gate.release()
            throw error
        }
    }

    /// Takes the ledger storage holds, after a write whose outcome is not
    /// known or after someone else wrote it. The ledger must verify and hold
    /// the last head this book knows was stored, so a ledger cut back or
    /// replaced is not taken. Whether the record of the failed append is in
    /// it is then read from `reading`.
    public func reopen(on stored: GroupLedger, knownHeads: [GroupLedgerHead] = []) async throws {
        await gate.acquire()
        let known = knownHeads + [ledger.head]
        guard case .verified(let storedView) = stored.read(nodeKey: nodeKey, knownHeads: known) else {
            let verdict = stored.verdict(nodeKey: nodeKey, knownHeads: known)
            await gate.release()
            throw GroupLedgerError.notValid(verdict == .valid ? .brokenChain : verdict)
        }
        ledger = stored
        view = storedView
        writeFailed = false
        await gate.release()
    }

    /// The book's reading, after trying the book's `reload` once more when a
    /// write failed.
    func recoveredReading() async -> GroupLedgerReading {
        await gate.acquire()
        if writeFailed {
            await recoverHoldingGate()
        }
        let reading = self.reading
        await gate.release()
        return reading
    }

    /// After a failed write: takes what the store holds when it verifies
    /// and holds the last head this book stored. One failed write is then
    /// one refused act, not a ledger closed for every group until restart.
    private func recoverHoldingGate() async {
        guard let reload, let stored = await reload() else { return }
        guard case .verified(let storedView) = stored.read(nodeKey: nodeKey, knownHeads: [ledger.head]) else {
            return
        }
        ledger = stored
        view = storedView
        writeFailed = false
    }

    private func appendHoldingGate(
        _ entry: GroupLedgerEntry, actor: IdentityPublicKeyDescriptor, now: Date
    ) async throws -> GroupLedgerAppended {
        if writeFailed {
            // What the store holds may be taken now: the reload decides, as
            // it did right after the failed write.
            await recoverHoldingGate()
        }
        guard writeFailed == false else { throw GroupLedgerError.unavailable }
        // The record is checked against what the ledger says now, which the
        // book already holds: the ledger is not read through again for every
        // record.
        let prepared = try GroupLedger.prepare(entry, after: view, actor: actor, now: now)
        let signature: Data
        do {
            signature = try await sign(prepared.append.signingData)
        } catch {
            throw GroupLedgerError.signatureRefused
        }
        let previous = ledger.head
        let next = try ledger.committing(prepared.append, signature: signature)
        do {
            try await store(next, previous)
        } catch GroupLedgerError.headMoved {
            writeFailed = true
            await recoverHoldingGate()
            throw GroupLedgerError.headMoved
        } catch {
            writeFailed = true
            await recoverHoldingGate()
            throw GroupLedgerError.outcomeUnknown
        }
        ledger = next
        view = GroupLedgerView(records: next.records, head: next.head, replay: prepared.replay)
        return GroupLedgerAppended(record: prepared.append.record, head: next.head)
    }
}
