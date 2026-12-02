// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

// Keeps a node's status mirror of one trusted group fresh, on a node that
// relies on the group's role credentials and does not host the group.
//
// The node names the group it trusts: its anchor and the issuer DID that
// signs for it, from its own configuration (what `trust.list` listed). It
// says how to fetch the group's `status.list`; the answer is untrusted bytes.
// The mirror hands the registry only a list that
//   - decodes as a status list,
//   - names exactly that issuer DID and exactly that anchor (a list another
//     group signed, or one this issuer signed for another anchor, is never
//     installed for this group),
//   - is signed by that DID's key,
//   - comes with the group's signed statement that it is the group's
//     current list (`GroupStatusFreshness`: same DID, same anchor, same
//     sequence and payload hash), made no longer ago than the window allows
//     and not ahead of this node's clock by more than clocks differ, and
//   - is not older than the highest list the node has accepted from that
//     issuer, across restarts (the high-water marks are loaded from the
//     node's anchor store before the first list, and a raised mark is
//     stored before the list that raised it is served).
// The mirror's age is counted from the statement's instant, not from when
// the bytes arrived. Offering the same list again with a newer statement
// renews it: that is the heartbeat. The default refresh is a fifth of the
// registry's ten-minute window, so a fetch or two can fail before a check
// reads `unknown`.
//
// What freshness means here: the group itself said, at most the window
// ago, that this list was its current one. Whoever answers the fetch (a
// bridge, a cache, another host at that endpoint) can only hand on what
// the group signed: replaying an old answer keeps the mirror fresh until
// the window has passed since the group signed it, and no longer.
//
// When the mirror cannot do any of this it changes nothing: the registry's
// own age rule then turns the group's credentials `unknown` once the last
// good list is older than the window. Nothing fails open.

/// A group a node trusts: its anchor and the DID that signs its credentials.
public struct GroupTrustedIssuer: Hashable, Sendable, Codable {
    public let anchor: GroupAnchor
    /// did:key of the group's custodian key.
    public let issuerDID: String

    public init(anchor: GroupAnchor, issuerDID: String) {
        self.anchor = anchor
        self.issuerDID = issuerDID
    }
}

/// Why a refresh installed nothing. No case carries anything from the
/// fetched bytes.
public enum GroupStatusMirrorFailure: String, Error, Equatable, Sendable, CaseIterable {
    /// The fetch threw, or answered nothing a status list was read from.
    case fetchFailed = "status_fetch_failed"
    /// The bytes are not a status list.
    case malformed = "status_list_malformed"
    /// The list names another issuer DID than the trusted one.
    case wrongIssuer = "status_list_wrong_issuer"
    /// The list names another anchor than the trusted group's.
    case wrongAnchor = "status_list_wrong_anchor"
    /// The list is not signed by the trusted DID's key.
    case signatureInvalid = "status_list_signature_invalid"
    /// The answer carries no statement that the list is current, or one
    /// that is not about this list, not signed by the trusted DID's key, or
    /// dated ahead of this node's clock by more than clocks differ.
    case freshnessInvalid = "status_list_freshness_invalid"
    /// The group's latest statement that the list is current is older than
    /// the window. Whoever answered may be replaying an old answer.
    case stale = "status_list_stale"
    /// The list is older than one the node has accepted, or another list at
    /// the sequence of the highest one.
    case rollback = "status_list_rollback"
    /// The node's high-water marks could not be loaded or stored. Nothing
    /// is installed on marks the node cannot keep.
    case marksUnavailable = "status_marks_unavailable"
}

/// What the mirror holds for its group now.
public enum GroupStatusMirrorHealth: Equatable, Sendable {
    /// A list of the group is mirrored and fresh.
    case fresh(sequence: Int, age: TimeInterval)
    /// Checks against the group read `unknown`. The failure of the last
    /// refresh, when it failed.
    case unknown(GroupStatusMirrorFailure?)
}

/// Why a mirror could not be made. Nothing was fetched.
public enum GroupStatusMirrorConfigurationError: String, Error, Equatable, Sendable, CaseIterable {
    /// The issuer DID is not a did:key this node can verify with.
    case issuerNotADIDKey = "issuer_not_a_did_key"
    /// The refresh interval is not positive, or not at most half the
    /// maximum age: one missed fetch would then leave the mirror stale.
    case refreshIntervalTooLong = "refresh_interval_too_long"
}

public actor GroupStatusMirror {
    /// Fetches the group's `status.list` answer: the signed list's bytes and
    /// the signed statement beside them. Its output is untrusted.
    /// `GroupStatusListAnswer(_:)` reads it from the answer's value, and
    /// `GroupStatusListAnswer.Field` names its fields for a transport of
    /// one's own.
    public typealias Fetch = @Sendable () async throws -> GroupStatusListAnswer

    /// How far ahead of this node's clock a statement may be dated, for
    /// clocks that differ between nodes.
    public static let clockAllowance: TimeInterval = GroupCredentialStatusCheck.issuanceClockAllowance

    /// A fifth of `CredentialStatusRegistry.defaultMaximumAge`.
    public static let defaultRefreshInterval: TimeInterval = 120
    /// How soon a refresh that failed is tried again.
    public static let defaultRetryInterval: TimeInterval = 15

    public nonisolated let group: GroupTrustedIssuer
    public nonisolated let refreshInterval: TimeInterval
    public nonisolated let maximumAge: TimeInterval

    private let registry: CredentialStatusRegistry
    private let markStore: any GroupNodeAnchorStoring
    private let fetch: Fetch
    private let clock: @Sendable () -> Date
    private var marksBound = false
    private var lastFailure: GroupStatusMirrorFailure?
    private var loop: Task<Void, Never>?

    /// - Parameters:
    ///   - group: The group the node trusts, from its own configuration.
    ///   - registry: The mirror checks read. The process's own by default,
    ///     which `TrustedIssuerCell` and `GroupCredentialStatusCheck` read.
    ///   - markStore: Where the node keeps its high-water marks: the same
    ///     store its group host uses, when it runs one.
    ///   - refreshInterval: How often `start()` fetches. At most half of
    ///     `maximumAge`.
    ///   - maximumAge: The age the node's checks allow: a statement older
    ///     than this is not taken, and `health()` reads against it.
    ///   - clock: This node's clock, for `start()` and the defaults of
    ///     `refresh(now:)` and `health(now:)`.
    ///   - fetch: How to read the group's `status.list`.
    public init(
        trusting group: GroupTrustedIssuer,
        registry: CredentialStatusRegistry = .shared,
        markStore: any GroupNodeAnchorStoring,
        refreshInterval: TimeInterval = GroupStatusMirror.defaultRefreshInterval,
        maximumAge: TimeInterval = CredentialStatusRegistry.defaultMaximumAge,
        clock: @escaping @Sendable () -> Date = { Date() },
        fetch: @escaping Fetch
    ) throws {
        guard group.issuerDID.hasPrefix("did:key:"),
              (try? DIDKeyParser.extractPublicKeyAndDID(from: group.issuerDID)) != nil else {
            throw GroupStatusMirrorConfigurationError.issuerNotADIDKey
        }
        guard refreshInterval.isFinite, maximumAge.isFinite, refreshInterval > 0,
              refreshInterval * 2 <= maximumAge else {
            throw GroupStatusMirrorConfigurationError.refreshIntervalTooLong
        }
        self.group = group
        self.registry = registry
        self.markStore = markStore
        self.refreshInterval = refreshInterval
        self.maximumAge = maximumAge
        self.fetch = fetch
        self.clock = clock
    }

    /// Fetches the list once and installs it when it is the trusted group's.
    /// Returns the sequence the mirror holds after it.
    @discardableResult
    public func refresh(now: Date? = nil) async throws -> Int {
        do {
            let sequence = try await refreshOnce(now: now ?? clock())
            lastFailure = nil
            return sequence
        } catch let failure as GroupStatusMirrorFailure {
            lastFailure = failure
            throw failure
        }
    }

    private func refreshOnce(now: Date) async throws -> Int {
        // The marks first: no list is installed on marks the node has not
        // read, or cannot store.
        if marksBound == false {
            do {
                try await GroupStatusHighWaterMarks.bind(registry, to: markStore, heldBy: self)
            } catch {
                throw GroupStatusMirrorFailure.marksUnavailable
            }
            marksBound = true
        }
        let answer: GroupStatusListAnswer
        do {
            answer = try await fetch()
        } catch {
            throw GroupStatusMirrorFailure.fetchFailed
        }
        let list: OrganizationRoleStatusList
        do {
            list = try JSONDecoder().decode(OrganizationRoleStatusList.self, from: answer.statusListJSON)
        } catch {
            throw GroupStatusMirrorFailure.malformed
        }
        guard list.issuerDID == group.issuerDID else {
            throw GroupStatusMirrorFailure.wrongIssuer
        }
        guard list.organizationAnchorID == group.anchor.id else {
            throw GroupStatusMirrorFailure.wrongAnchor
        }
        guard list.signatureIsValid() else {
            throw GroupStatusMirrorFailure.signatureInvalid
        }
        // The group's own word that this list is current, and since when.
        guard let freshnessJSON = answer.freshnessJSON,
              let freshness = try? JSONDecoder().decode(GroupStatusFreshness.self, from: freshnessJSON),
              freshness.isAbout(list),
              freshness.signatureIsValid(),
              let attested = freshness.attestedInstant,
              attested <= now.addingTimeInterval(Self.clockAllowance) else {
            throw GroupStatusMirrorFailure.freshnessInvalid
        }
        guard now.timeIntervalSince(attested) <= maximumAge else {
            throw GroupStatusMirrorFailure.stale
        }
        do {
            // The mirror is as fresh as the group's statement, never fresher
            // than this node's clock.
            try await registry.accept(list, now: min(attested, now))
        } catch let error as CredentialStatusMirrorError {
            switch error {
            case .signatureInvalid, .issuerMismatch:
                throw GroupStatusMirrorFailure.signatureInvalid
            case .sequenceNotNewer, .sequenceBelowHighWaterMark, .notTheListAtHighWaterMark:
                throw GroupStatusMirrorFailure.rollback
            }
        } catch {
            // The saver could not store a raised mark: the list was not
            // installed.
            throw GroupStatusMirrorFailure.marksUnavailable
        }
        return list.sequence
    }

    /// What checks against the group would find now.
    public func health(now: Date? = nil) async -> GroupStatusMirrorHealth {
        let detail = await registry.statusDetail(
            issuerDID: group.issuerDID, credentialID: "", now: now ?? clock(), maximumAge: maximumAge)
        guard detail.decision != .unknown,
              detail.organizationAnchorID == group.anchor.id,
              let sequence = detail.sequence, let age = detail.age else {
            return .unknown(lastFailure)
        }
        return .fresh(sequence: sequence, age: age)
    }

    /// Refreshes now and then every `refreshInterval`, sooner after a
    /// failure, until `stop()`. Calling it again while it runs does nothing.
    /// The loop holds the mirror weakly: a mirror nobody holds stops at its
    /// next pause.
    public func start() {
        guard loop == nil else { return }
        let interval = refreshInterval
        let retry = min(Self.defaultRetryInterval, interval)
        loop = Task { [weak self] in
            while Task.isCancelled == false {
                guard let self else { return }
                let pause: TimeInterval
                do {
                    try await self.refresh()
                    pause = interval
                } catch {
                    pause = retry
                }
                do {
                    try await Task.sleep(nanoseconds: UInt64(pause * 1_000_000_000))
                } catch {
                    return
                }
            }
        }
    }

    public func stop() {
        loop?.cancel()
        loop = nil
    }

    /// A fetch that reads `status.list` from the group cell at `endpoint`
    /// through `resolver`, as `requester`, who must prove control of its key
    /// to the cell, and hands on the signed bytes. The resolver may reach
    /// the cell over a bridge, or something else may answer at that
    /// endpoint: the bytes are checked as any others, and an old answer
    /// replayed goes stale as the group's statement in it ages.
    public static func cellFetch(
        resolver: CellResolverProtocol,
        endpoint: String,
        requester: Identity
    ) -> Fetch {
        {
            guard let cell = try await resolver.cellAtEndpoint(endpoint: endpoint, requester: requester) as? Meddle,
                  let answer = GroupStatusListAnswer(
                    try await cell.get(keypath: GroupEntityContract.statusList, requester: requester)) else {
                throw GroupStatusMirrorFailure.fetchFailed
            }
            return answer
        }
    }
}

extension GroupEntityHost {
    /// A mirror of `group`'s status list for this node: it fetches
    /// `status.list` from the group cell at `endpoint` through this host's
    /// resolver as the node owner, feeds the process's registry, and keeps
    /// the node's high-water marks in this host's node anchor store. Call
    /// `start()` on it, and hold it for as long as the node relies on the
    /// group.
    ///
    /// The group is not trusted by being mirrored: the node's TrustedIssuers
    /// must still list it for a context before a credential of it passes.
    public func statusMirror(
        of group: GroupTrustedIssuer,
        from endpoint: String,
        refreshInterval: TimeInterval = GroupStatusMirror.defaultRefreshInterval
    ) throws -> GroupStatusMirror {
        try GroupStatusMirror(
            trusting: group,
            registry: .shared,
            markStore: adapters.nodeAnchor,
            refreshInterval: refreshInterval,
            clock: context.clock,
            fetch: GroupStatusMirror.cellFetch(resolver: resolver, endpoint: endpoint, requester: nodeOwner))
    }
}
