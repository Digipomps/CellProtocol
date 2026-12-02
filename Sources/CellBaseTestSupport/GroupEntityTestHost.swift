// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import CellBase

// The test host of the group entity. A production host has no clock to set:
// `GroupEntityHost.init(resolver:identityVault:nodeOwner:adapters:)` takes
// none and reads the system's. A test needs to stand before, inside and after
// a genesis window, so this product, and only this product, can make a host
// with a clock of its own: the clocked initialiser has package access, and
// this target is the one in the package that names it.
//
// What makes it visible: every state a cell of a test host serves carries
// `testHost: true`, and a test host refuses every group whose definition
// requires a non-exportable key.

/// A clock a test moves by hand. One host reads one clock for its whole
/// life; there is no process-wide clock to set.
public final class GroupTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    public init(_ now: Date) {
        current = now
    }

    public var now: Date {
        get {
            lock.lock()
            defer { lock.unlock() }
            return current
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            current = newValue
        }
    }
}

public extension GroupEntityHost {
    /// A host for tests, with its own clock and heartbeat interval. Both are
    /// fixed for the life of the host.
    ///
    /// - Parameters:
    ///   - clock: Read whenever the host or one of its cells needs the time.
    ///   - heartbeat: Seconds between a ready vault's offers of its status
    ///     list. Must be above zero.
    convenience init(
        testing resolver: CellResolver,
        identityVault: IdentityVaultProtocol,
        nodeOwner: Identity,
        adapters: GroupHostAdapters,
        clock: GroupTestClock,
        heartbeat: TimeInterval = GroupEntityHost.heartbeatInterval
    ) async throws {
        try await self.init(
            testingResolver: resolver,
            identityVault: identityVault,
            nodeOwner: nodeOwner,
            adapters: adapters,
            clock: { clock.now },
            heartbeatInterval: heartbeat
        )
    }
}

/// A fresh-authentication verifier for tests. It accepts evidence whose
/// method is `test` and whose challenge is exactly the one the group cell
/// expects, for any approver, with no key and no ceremony. It is therefore
/// no stronger than its caller; it only exists in this product.
///
/// What makes an approval single-use and bound to one proposal, decision
/// and approver is the group cell's, not this verifier's: the cell redeems
/// its outstanding nonce against the evidence's challenge before it asks
/// any verifier, so a challenge it did not issue, or has already taken, is
/// refused as it would be on a real host. The verifier itself only takes
/// its own method and the challenge it is handed.
public struct AcceptingFreshAuthVerifier: GroupApprovalFreshAuthVerifying {
    /// The evidence method this verifier takes, and the only one.
    public static let method = "test"

    public init() {}

    /// Evidence this verifier accepts for `challenge`.
    public static func evidence(for challenge: Data, at now: Date = Date()) -> IdentityLinkFreshAuthEvidence {
        IdentityLinkFreshAuthEvidence(
            method: method,
            challenge: challenge,
            performedAt: ISO8601DateFormatter().string(from: now))
    }

    public func verify(
        evidence: IdentityLinkFreshAuthEvidence,
        expectedChallenge: Data,
        approver: IdentityPublicKeyDescriptor,
        now: Date
    ) async -> Bool {
        evidence.method == Self.method && evidence.challenge == expectedChallenge
    }
}
