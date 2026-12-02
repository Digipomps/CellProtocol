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
// In this stage it holds the ledger and nothing else: it registers no key,
// so nobody, the node owner included, reads or writes anything through it.
// The host writes the ledger through `store(_:replacing:)`, one compare and
// swap at a time, with a verified persist. Describe, declare, trust listing
// and creation are later keys of this same cell; the stored form stays.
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

public final class GroupDirectoryCell: GeneralCell, VerifiablePersistedState {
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

    public required init(owner: Identity) async {
        await super.init(owner: owner)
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

    /// No key and no contract: what the cell holds is the host's to read.
    public override func installCellRuntimeBindingsForAccess() async throws {
        agreementAdmissionPolicy = .ownerApprovalRequired
        agreementTemplate.conditions = []
        agreementTemplate.grants = []
    }
}
