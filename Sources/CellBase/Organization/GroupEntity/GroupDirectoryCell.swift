// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

// The node-level cell of the groups on one resolver. It is owned by the node
// owner and holds the node ledger: the signed, hash-chained record of which
// cells each group has, which groups were declared, and which are stopped.
//
// The host writes the ledger through `store(_:replacing:)`, one compare and
// swap at a time, with a verified persist; no key of the cell writes it
// directly. The keys (GroupDirectoryCell+Access.swift) are answered only
// once the host that opened the ledger has attached itself to the cell, and
// every write a key makes goes through that host and the ledger.
//
// Nothing here decides whether the ledger is to be believed. The host reads
// it back and verifies it against the node owner's key from the identity
// vault and against the last head the node anchor store knows.

/// Why the directory cell did not take a ledger.
enum GroupDirectoryCellError: Error, Equatable, Sendable {
    /// The cell holds a ledger with another head than the one the write
    /// replaces. Nothing was written.
    case headMoved
    /// The write was not confirmed by reading it back. What storage holds is
    /// not known.
    case persistenceUnavailable
}

public final class GroupDirectoryCell: GeneralCell, VerifiablePersistedState, MeddleOperationAuthorizationRequirementProviding {
    /// The cell's name in its resolver.
    public static let cellName = GroupNames.directoryCellName

    private enum CodingKeys: String, CodingKey {
        case ledger
    }

    private let lock = NSLock()
    private var committed: GroupLedger?
    /// Set only while a write is on its way to storage. `encode` writes it;
    /// reads never see it.
    private var pending: GroupLedger?
    private let gate = GroupMutationGate()
    /// The host that opened the ledger this cell holds. Held strongly: the
    /// resolver holds the cell, so the node's directory answers for as long
    /// as the resolver serves it, whether or not the application kept its
    /// host object. Memory only; a restart attaches the new host.
    private var attachedHost: GroupEntityHost?

    /// A node owner's directory cell has one UUID, taken from the owner's
    /// signing key. A node anchor that is lost therefore cannot hide the
    /// node's ledger: before a host starts a new ledger it looks in storage
    /// under this UUID, and a cell there is a ledger that was taken away.
    public required init(owner: Identity) async {
        await super.init(owner: owner)
        if let fingerprint = owner.signingPublicKeyFingerprint {
            let fixed = Self.uuid(forNodeOwnerFingerprint: fingerprint)
            uuid = fixed
            name = fixed
        }
    }

    /// The UUID of the directory cell of the node owner whose signing key
    /// has `fingerprint`.
    static func uuid(forNodeOwnerFingerprint fingerprint: String) -> String {
        var message = Data("haven.group.directory-cell-uuid.v1\n".utf8)
        message.append(Data(fingerprint.utf8))
        var bytes = Array(SHA256.hash(data: message).prefix(16))
        // Version 5 layout (name based, SHA), RFC 4122 variant.
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        let uuid = UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
        return uuid.uuidString
    }

    /// A ledger field that is there and does not decode makes the whole cell
    /// undecodable, so the host reads the ledger as unavailable. It is never
    /// read as "no ledger".
    public required init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        committed = try container.decodeIfPresent(GroupLedger.self, forKey: .ledger)
        try super.init(from: decoder)
    }

    public override func encode(to encoder: Encoder) throws {
        try super.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(lockedStored, forKey: .ledger)
    }

    private var lockedStored: GroupLedger? {
        lock.lock()
        defer { lock.unlock() }
        return pending ?? committed
    }

    /// The ledger the cell file holds, or will hold after the write in
    /// progress is confirmed.
    var ledger: GroupLedger? {
        lock.lock()
        defer { lock.unlock() }
        return committed
    }

    // MARK: Verified persist

    private struct DigestForm: Encodable {
        var uuid: String
        var ownerUUID: String
        var ownerKey: String?
        var ledger: GroupLedger?
    }

    public func persistedStateDigest() throws -> Data {
        let owner = storedOwnerIdentity
        let form = DigestForm(
            uuid: uuid,
            ownerUUID: owner.uuid,
            ownerKey: owner.signingPublicKeyFingerprint,
            ledger: lockedStored
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var message = Data("haven.group.directory-cell-state.v1\n".utf8)
        message.append(try encoder.encode(form))
        return Data(SHA256.hash(data: message))
    }

    // MARK: Writing

    /// Stores `next` in place of the ledger whose head is `replacing`, and
    /// only in place of that one. A cell that holds no ledger takes one only
    /// with `replacing` nil.
    ///
    /// The write is read back through storage and compared. Anything but a
    /// confirmed write throws, and the cell keeps the ledger it had.
    func store(_ next: GroupLedger, replacing: GroupLedgerHead?) async throws {
        await gate.acquire()
        do {
            try await storeHoldingGate(next, replacing: replacing)
            await gate.release()
        } catch {
            await gate.release()
            throw error
        }
    }

    private func storeHoldingGate(_ next: GroupLedger, replacing: GroupLedgerHead?) async throws {
        let moved: Bool = {
            lock.lock()
            defer { lock.unlock() }
            guard committed?.head == replacing else { return true }
            pending = next
            return false
        }()
        if moved {
            throw GroupDirectoryCellError.headMoved
        }
        guard let resolver = owningResolver else {
            setPending(nil)
            throw GroupDirectoryCellError.persistenceUnavailable
        }
        do {
            try await resolver.persistCellSnapshotVerified(self)
        } catch {
            setPending(nil)
            throw GroupDirectoryCellError.persistenceUnavailable
        }
        commit(next)
    }

    private func commit(_ next: GroupLedger) {
        lock.lock()
        defer { lock.unlock() }
        committed = next
        pending = nil
    }

    private func setPending(_ value: GroupLedger?) {
        lock.lock()
        pending = value
        lock.unlock()
    }

    // MARK: Access

    /// The keys are in GroupDirectoryCell+Access.swift.
    public override func installCellRuntimeBindingsForAccess() async throws {
        await installDirectoryBindings()
    }

    public override func validateCellSpecificAccess(
        _ requestedAccess: String,
        at keypath: String,
        for identity: Identity
    ) async -> Bool {
        isOpenKey(requestedAccess, at: keypath)
    }

    // MARK: The host

    /// Attaches the host that opened this cell's ledger, and sets the
    /// template its creation policy gives. Once only: a cell attached to one
    /// host is never attached to another.
    func attach(to host: GroupEntityHost) {
        let fresh: Bool = {
            lock.lock()
            defer { lock.unlock() }
            guard attachedHost == nil else { return false }
            attachedHost = host
            return true
        }()
        if fresh {
            applyTemplate(creation: host.adapters.creation)
        }
    }

    var host: GroupEntityHost? {
        lock.lock()
        defer { lock.unlock() }
        return attachedHost
    }
}
