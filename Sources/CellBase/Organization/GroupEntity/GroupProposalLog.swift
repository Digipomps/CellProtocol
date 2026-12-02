// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

// The group cell's own account of what its owners proposed and decided. The
// vault journal records only what the group key signed; a rejection, a
// pending approval and an expiry are recorded here. Every transition appends
// an event that carries the hash of the one before it, so events cannot be
// changed, reordered or taken out of the middle without the chain showing it.
// The latest ones can be cut off: the log lives on the same disk as the vault
// snapshot and is a tripwire, not a proof.

/// The kinds of event the log holds. `GroupProposalEvent.kind` is a string so
/// that a log written by a newer build still decodes.
public enum GroupProposalEventKind {
    public static let created = "created"
    public static let approved = "approved"
    public static let rejected = "rejected"
    public static let signed = "signed"
    public static let expired = "expired"
    public static let failed = "failed"
    public static let genesis = "genesis"

    public static let all: Set<String> = [created, approved, rejected, signed, expired, failed, genesis]
}

public enum GroupProposalLogError: Error, Equatable, Sendable {
    /// The log's own chain does not verify, so nothing may be appended to it.
    case chainBroken
    case unknownKind(String)
}

public struct GroupProposalEvent: Codable, Equatable, Sendable {
    /// Counts from 1.
    public var sequence: Int
    /// nil for the first event only.
    public var previousEventHash: Data?
    /// ISO 8601.
    public var at: String
    /// One of `GroupProposalEventKind`.
    public var kind: String
    public var proposalID: String?
    public var actorUUID: String
    public var detail: String

    public init(
        sequence: Int,
        previousEventHash: Data?,
        at: String,
        kind: String,
        proposalID: String?,
        actorUUID: String,
        detail: String
    ) {
        self.sequence = sequence
        self.previousEventHash = previousEventHash
        self.at = at
        self.kind = kind
        self.proposalID = proposalID
        self.actorUUID = actorUUID
        self.detail = detail
    }

    static let hashDomainSeparator = "haven.group.proposal-event.v1\n"

    /// SHA-256 over a tag and the event's canonical encoding. The tag keeps
    /// the hash from being taken for one over a journal entry or a proposal.
    public func eventHash() throws -> Data {
        var message = Data(Self.hashDomainSeparator.utf8)
        message.append(try CanonicalPayloadEncoder.data(for: self))
        return Data(SHA256.hash(data: message))
    }
}

public struct GroupProposalRecord: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable {
        case pending
        case signed
        case rejected
        case expired
        case failed
    }

    public var proposal: OrganizationActionProposal
    /// Exact bytes from the vault. Never re-encoded: the proposal's payload
    /// hash is over these bytes.
    public var payloadJSON: Data
    /// At most one per `approver.uuid`.
    public var approvals: [OrganizationApproval]
    public var status: Status
    public var statusReason: String?
    /// Credential id, status list sequence or policy version.
    public var resultRef: String?
    /// For a role, the recipient's descriptor as the proposal was asked
    /// for. Used to tell the holder once the role is signed; absent in logs
    /// written before it was kept.
    public var recipient: IdentityPublicKeyDescriptor?

    public init(
        proposal: OrganizationActionProposal,
        payloadJSON: Data,
        approvals: [OrganizationApproval] = [],
        status: Status = .pending,
        statusReason: String? = nil,
        resultRef: String? = nil,
        recipient: IdentityPublicKeyDescriptor? = nil
    ) {
        self.proposal = proposal
        self.payloadJSON = payloadJSON
        self.approvals = approvals
        self.status = status
        self.statusReason = statusReason
        self.resultRef = resultRef
        self.recipient = recipient
    }
}

public struct GroupProposalLog: Codable, Equatable, Sendable {
    public var records: [GroupProposalRecord]
    public var events: [GroupProposalEvent]

    public init(records: [GroupProposalRecord] = [], events: [GroupProposalEvent] = []) {
        self.records = records
        self.events = events
    }

    /// Appends one event that points at the hash of the last one. Refuses a
    /// kind the log does not have, and refuses to extend a chain that does
    /// not verify.
    public mutating func append(
        _ kind: String,
        proposalID: String?,
        actorUUID: String,
        detail: String,
        now: Date
    ) throws {
        guard GroupProposalEventKind.all.contains(kind) else {
            throw GroupProposalLogError.unknownKind(kind)
        }
        guard isIntact() else {
            throw GroupProposalLogError.chainBroken
        }
        events.append(GroupProposalEvent(
            sequence: events.count + 1,
            previousEventHash: try events.last?.eventHash(),
            at: IdentityLinkProtocolService.iso8601(now),
            kind: kind,
            proposalID: proposalID,
            actorUUID: actorUUID,
            detail: detail
        ))
    }

    /// True when the events count from 1 without a gap and each one carries
    /// the hash of the one before it. An empty log is intact.
    public func isIntact() -> Bool {
        var previous: Data?
        for (index, event) in events.enumerated() {
            guard event.sequence == index + 1, event.previousEventHash == previous else {
                return false
            }
            guard let hash = try? event.eventHash() else {
                return false
            }
            previous = hash
        }
        return true
    }
}

/// One mutation at a time per cell, in arrival order. Each group cell has its
/// own gate, so one group's work never waits behind another's.
actor GroupMutationGate {
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init() {}

    /// Callers waiting for the gate now.
    var waiterCount: Int { waiters.count }

    func acquire() async {
        if busy == false {
            busy = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    /// Hands the gate to the longest-waiting caller, or opens it.
    func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}
