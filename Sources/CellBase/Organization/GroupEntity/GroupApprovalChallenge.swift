// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

// What an owner's passkey answers when they approve or reject a proposal.
// The challenge binds four things: the proposal, the decision, the approver
// and a nonce the group cell issued for exactly that answer. The nonce is
// used once and lives at most 120 seconds, so an assertion somebody captured
// cannot be handed in a second time, for another decision, or later.

public enum GroupApprovalChallenge {
    public static let domainSeparator = "haven.group.approval.v2\n"
    /// A passkey assertion older than this is refused, and no nonce lives
    /// longer.
    public static let maximumAge: TimeInterval = 120
    /// Bytes in a nonce the group cell issues.
    public static let nonceLength = 32

    /// SHA-256 over the domain separator followed by four fields, each
    /// written as its length (four bytes, big-endian) and then its bytes:
    /// the proposal hash, the decision's raw value, the approver's uuid and
    /// the nonce. The lengths keep one field from being read as part of the
    /// next. The decision is part of the challenge, so an assertion given to
    /// reject cannot be placed in an approval.
    public static func challenge(
        proposalHash: Data,
        decision: OrganizationApprovalDecision,
        approverUUID: String,
        nonce: Data
    ) -> Data {
        Data(SHA256.hash(data: message(
            proposalHash: proposalHash, decision: decision, approverUUID: approverUUID, nonce: nonce)))
    }

    /// The bytes the challenge is the SHA-256 of.
    static func message(
        proposalHash: Data,
        decision: OrganizationApprovalDecision,
        approverUUID: String,
        nonce: Data
    ) -> Data {
        var message = Data(domainSeparator.utf8)
        for field in [proposalHash, Data(decision.rawValue.utf8), Data(approverUUID.utf8), nonce] {
            let count = UInt32(truncatingIfNeeded: field.count)
            message.append(contentsOf: [
                UInt8(truncatingIfNeeded: count >> 24),
                UInt8(truncatingIfNeeded: count >> 16),
                UInt8(truncatingIfNeeded: count >> 8),
                UInt8(truncatingIfNeeded: count),
            ])
            message.append(field)
        }
        return message
    }
}

/// Why a challenge was not accepted, or a nonce not issued. Fixed codes.
public enum GroupApprovalNonceRefusal: String, Error, Equatable, Sendable, CaseIterable {
    /// No nonce is outstanding for this proposal, decision and approver:
    /// none was asked for, it was already used, or the cell has restarted.
    case missing = "fresh_auth_nonce_missing"
    case expired = "fresh_auth_nonce_expired"
    /// The challenge is not the one the outstanding nonce gives.
    case challengeMismatch = "fresh_auth_challenge_mismatch"
    /// Too many nonces are outstanding. They expire within two minutes.
    case limit = "fresh_auth_nonce_limit"
}

/// What the group cell hands an owner who is about to decide.
public struct GroupApprovalNonce: Equatable, Sendable {
    public let nonce: Data
    /// What the passkey must answer.
    public let challenge: Data
    public let expiresAt: Date
}

/// The nonces one group cell has issued and not yet seen used. One nonce per
/// proposal, decision and approver; asking again replaces the one before.
///
/// The book is memory only and deliberately not `Codable`: nothing in it
/// survives a restart, so every nonce issued before a restart is refused
/// after it. It is a value; the cell that holds it guards it.
///
/// Two bounds. One approver holds at most `maximumOutstandingPerApprover`:
/// asking for one more drops that approver's own oldest, so nobody is held
/// up by what somebody else asked for, and an approver who asks for many
/// loses only their own. The book as a whole holds at most
/// `maximumOutstanding`, which is what 64 owners can hold between them.
public struct GroupApprovalNonceBook: Sendable {
    public static let maximumOutstandingPerApprover = 16
    public static let maximumOutstanding = 1024

    private struct Key: Hashable, Sendable {
        var proposalHash: Data
        var decision: String
        var approverUUID: String
    }

    private struct Entry: Sendable {
        var nonce: Data
        var issuedAt: Date
        var expiresAt: Date
        /// The order of issue, for two nonces of the same instant.
        var sequence: UInt64

        func isLive(at now: Date) -> Bool {
            now >= issuedAt && now < expiresAt
        }
    }

    private var outstanding: [Key: Entry] = [:]
    private var issued: UInt64 = 0

    public init() {}

    /// Nonces issued and neither used nor yet swept away.
    public var outstandingCount: Int { outstanding.count }

    /// Issues a fresh nonce for one answer, valid for
    /// `GroupApprovalChallenge.maximumAge` from `now`.
    public mutating func issue(
        proposalHash: Data,
        decision: OrganizationApprovalDecision,
        approverUUID: String,
        now: Date
    ) throws -> GroupApprovalNonce {
        var generator = SystemRandomNumberGenerator()
        return try issue(
            proposalHash: proposalHash, decision: decision, approverUUID: approverUUID,
            now: now, using: &generator)
    }

    mutating func issue<Generator: RandomNumberGenerator>(
        proposalHash: Data,
        decision: OrganizationApprovalDecision,
        approverUUID: String,
        now: Date,
        using generator: inout Generator
    ) throws -> GroupApprovalNonce {
        // A nonce the clock says is not yet issued goes too: after a clock
        // step back it could otherwise outlive the two minutes it was given.
        outstanding = outstanding.filter { $0.value.isLive(at: now) }
        let key = Key(proposalHash: proposalHash, decision: decision.rawValue, approverUUID: approverUUID)
        if outstanding[key] == nil {
            let own = outstanding.filter { $0.key.approverUUID == approverUUID }
            if own.count >= Self.maximumOutstandingPerApprover {
                // The approver's own oldest makes room. Ties go by order of issue, so
                // that which one goes does not depend on dictionary order.
                let oldest = own.min {
                    ($0.value.issuedAt, $0.value.sequence) < ($1.value.issuedAt, $1.value.sequence)
                }
                if let oldest {
                    outstanding[oldest.key] = nil
                }
            }
            guard outstanding.count < Self.maximumOutstanding else {
                throw GroupApprovalNonceRefusal.limit
            }
        }
        issued &+= 1
        var nonce = Data(capacity: GroupApprovalChallenge.nonceLength)
        for _ in 0..<GroupApprovalChallenge.nonceLength {
            nonce.append(UInt8.random(in: UInt8.min...UInt8.max, using: &generator))
        }
        let expiresAt = now.addingTimeInterval(GroupApprovalChallenge.maximumAge)
        outstanding[key] = Entry(nonce: nonce, issuedAt: now, expiresAt: expiresAt, sequence: issued)
        return GroupApprovalNonce(
            nonce: nonce,
            challenge: GroupApprovalChallenge.challenge(
                proposalHash: proposalHash, decision: decision, approverUUID: approverUUID, nonce: nonce),
            expiresAt: expiresAt
        )
    }

    /// Accepts `challenge` when it is the one the outstanding nonce for this
    /// proposal, decision and approver gives, and uses the nonce up. Throws a
    /// `GroupApprovalNonceRefusal` otherwise. An expired nonce is dropped; a
    /// wrong challenge leaves the outstanding nonce in place.
    public mutating func redeem(
        challenge: Data,
        proposalHash: Data,
        decision: OrganizationApprovalDecision,
        approverUUID: String,
        now: Date
    ) throws {
        let key = Key(proposalHash: proposalHash, decision: decision.rawValue, approverUUID: approverUUID)
        guard let entry = outstanding[key] else {
            throw GroupApprovalNonceRefusal.missing
        }
        guard entry.isLive(at: now) else {
            outstanding[key] = nil
            throw GroupApprovalNonceRefusal.expired
        }
        let expected = GroupApprovalChallenge.challenge(
            proposalHash: proposalHash, decision: decision, approverUUID: approverUUID, nonce: entry.nonce)
        guard Self.constantTimeEqual(expected, challenge) else {
            throw GroupApprovalNonceRefusal.challengeMismatch
        }
        outstanding[key] = nil
    }

    private static func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var difference: UInt8 = 0
        for (x, y) in zip(a, b) {
            difference |= x ^ y
        }
        return difference == 0
    }
}
