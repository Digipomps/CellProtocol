// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

// The check a consumer makes right before a write that relies on a group's
// role credential: is this credential, from this group, still good now?
//
// The consumer names the group it trusts (anchor) and the key it trusts for
// it (issuer DID), as its own configuration holds them; nothing is taken from
// the credential for that. The answer is valid only when all of this holds:
//   - the credential is an organization role credential of that anchor,
//     issued under that DID and signed by its key;
//   - it is in force now: issued no later than now (with a small allowance
//     for clocks that differ between nodes), and its signed `validUntil`
//     has not passed;
//   - the node mirrors a status list for that DID, signed by it, for that
//     same anchor (a list another group signed for its own DID is never the
//     list of this one);
//   - the mirror is fresh;
//   - the list does not revoke the credential.
// Anything else fails closed, with the reason. The list's sequence is given
// with every answer where a list is held, so a consumer can log which list
// it decided on.
//
// Before an operation that needs a role, the consumer also names the role
// (and, if it wants, the group's credential type), and the requester who
// presents the credential: the credential's subject must be that
// requester's own DID. The same check serves an Agreement condition (with
// the requester from the `ConnectContext`) and a cell right before a write.
// A decision holds for the instant it is made, so a cell checks again as the
// last `await` before it writes, or writes inside `performIfValid`, where no
// status list can land between the decision and the write.
//
// The mirror is fed by `GroupStatusMirror` on a node that does not host the
// group, and by the group's own vault cell on the node that does.

/// Why a credential is, or is not, good to act on now.
public enum GroupCredentialStatusDecision: String, Equatable, Sendable, CaseIterable {
    case valid
    case revoked
    /// No mirrored list for the issuer, or it is older than allowed.
    case unknown
    /// The credential's issuer is not the DID the consumer trusts for the
    /// group, or its signature does not verify under that DID's key.
    case issuerMismatch
    /// The credential, or the mirrored list, is for another group.
    case anchorMismatch
    /// The credential is not an organization role credential, has no id,
    /// or has no `validUntil` this check can read.
    case notARoleCredential
    /// The credential's signed `validUntil` has passed. Expiry ends a role
    /// without a revocation.
    case expired
    /// The credential says it was issued later than now.
    case notYetValid
    /// The credential's subject is not the requester who presents it, or
    /// the requester has no key a subject can name.
    case subjectMismatch
    /// The credential gives another role than the one the operation needs.
    case roleMismatch
    /// The credential is not of the credential type the consumer requires.
    case credentialTypeMismatch
    /// Only from `GroupRoleCondition`: the node's TrustedIssuers does not
    /// trust the group's issuer for the condition's trust context. The node
    /// owner has not listed it there, has delisted it, or the node has no
    /// TrustedIssuers the condition can reach.
    case notTrustedByNode
}

public struct GroupCredentialStatus: Equatable, Sendable {
    public let decision: GroupCredentialStatusDecision
    /// The sequence of the mirrored list the decision used, when one is held.
    public let sequence: Int?
    /// Seconds since the mirror last accepted or refreshed that list.
    public let age: TimeInterval?
    /// The id of the credential that was checked, when it has one.
    public let credentialID: String?
    /// The instant the decision holds for.
    public let checkedAt: Date?

    init(
        decision: GroupCredentialStatusDecision,
        sequence: Int? = nil,
        age: TimeInterval? = nil,
        credentialID: String? = nil,
        checkedAt: Date? = nil
    ) {
        self.decision = decision
        self.sequence = sequence
        self.age = age
        self.credentialID = credentialID
        self.checkedAt = checkedAt
    }

    public var isValid: Bool { decision == .valid }

    /// What an Agreement condition answers for this decision: met only when
    /// valid. Every other decision is `.unresolved`, as `ProvedClaimCondition`
    /// answers a credential it cannot accept.
    public var conditionState: ConditionState { isValid ? .met : .unresolved }
}

/// What an operation needs from the requester's role credential: the group
/// the consumer trusts (its anchor and the issuer DID that signs for it, both
/// from the consumer's own configuration, as `trust.list` listed them) and
/// the role. Nothing is taken from the credential for these.
public struct GroupRoleRequirement: Equatable, Sendable {
    public let anchor: GroupAnchor
    public let issuerDID: String
    /// `credentialSubject.role` must be exactly this.
    public let role: String
    /// When set, the credential's `type` must contain it: the group's own
    /// credential type.
    public let credentialType: String?

    public init(anchor: GroupAnchor, issuerDID: String, role: String, credentialType: String? = nil) {
        self.anchor = anchor
        self.issuerDID = issuerDID
        self.role = role
        self.credentialType = credentialType
    }
}

/// Thrown by `GroupCredentialStatusCheck.performIfValid` when the credential
/// is not good to act on. The write was not run.
public struct GroupCredentialNotValid: Error, Equatable, Sendable {
    public let status: GroupCredentialStatus

    public init(status: GroupCredentialStatus) {
        self.status = status
    }

    public var decision: GroupCredentialStatusDecision { status.decision }
}

public enum GroupCredentialStatusCheck {
    /// How far a credential's issuance date may lie ahead of the checking
    /// node's clock, for clocks that differ between nodes.
    public static let issuanceClockAllowance: TimeInterval = 300

    /// Checks `credential` against the mirrored status list of the group
    /// `anchor` whose credentials `issuerDID` signs.
    ///
    /// It does not ask who presents the credential or which role it gives;
    /// an operation that relies on a role uses
    /// `check(_:presentedBy:requirement:registry:now:maximumAge:)`.
    ///
    /// - Parameters:
    ///   - registry: The node's mirror. The process's own by default.
    ///   - maximumAge: How old the mirror may be, in seconds.
    public static func check(
        _ credential: VCClaim,
        anchor: GroupAnchor,
        issuerDID: String,
        registry: CredentialStatusRegistry = .shared,
        now: Date = Date(),
        maximumAge: TimeInterval = CredentialStatusRegistry.defaultMaximumAge
    ) async -> GroupCredentialStatus {
        let held: Held
        switch await examine(credential, anchor: anchor, issuerDID: issuerDID, presented: nil, now: now) {
        case .failed(let status): return status
        case .held(let found): held = found
        }
        let detail = await registry.statusDetail(
            issuerDID: issuerDID, credentialID: credential.id, now: now, maximumAge: maximumAge)
        return held.decide(detail, anchor: anchor, at: now)
    }

    // MARK: Per operation

    /// The check a consumer makes before an operation that needs a role of
    /// a group: is this credential, presented by this requester, a role
    /// `requirement` names, from the group and issuer it names, in force and
    /// not revoked on a fresh list now?
    ///
    /// Valid only when all of this holds, and in this order, each failure
    /// with its own decision:
    ///   - an organization role credential with an id (`notARoleCredential`);
    ///   - for `requirement.anchor` (`anchorMismatch`);
    ///   - issued by `requirement.issuerDID` and signed by its key
    ///     (`issuerMismatch`);
    ///   - its subject is the requester's own DID (`subjectMismatch`);
    ///   - of `requirement.credentialType` when one is set
    ///     (`credentialTypeMismatch`);
    ///   - giving `requirement.role` (`roleMismatch`);
    ///   - a readable `validUntil` (`notARoleCredential`) that has not passed
    ///     (`expired`), issued no later than now (`notYetValid`);
    ///   - a fresh mirrored list of that issuer, for that anchor
    ///     (`unknown`, `anchorMismatch`), that does not revoke it (`revoked`).
    ///
    /// The answer carries the sequence of the list it used.
    ///
    /// `requester` must be the identity the caller has already
    /// authenticated for this call, as a cell's intercept is handed it.
    ///
    /// **Right before a write.** An answer holds for the instant it was
    /// made. A cell that writes on it must make this check the last `await`
    /// before the write, and then write without awaiting anything else:
    ///
    /// ```swift
    /// let status = await GroupCredentialStatusCheck.check(
    ///     credential, presentedBy: requester, requirement: requirement)
    /// guard status.isValid else { throw MyRefusal(status.decision) }
    /// try commitStaffChange(payload)   // synchronous: no await in between
    /// ```
    ///
    /// A check made earlier, at admission or at the start of the call, does
    /// not count: a revocation can land on the mirror while the call waits
    /// for anything else. Where the write itself can be synchronous, prefer
    /// `performIfValid`, which closes the window entirely and runs the write
    /// in the caller's own isolation.
    public static func check(
        _ credential: VCClaim,
        presentedBy requester: Identity,
        requirement: GroupRoleRequirement,
        registry: CredentialStatusRegistry = .shared,
        now: Date = Date(),
        maximumAge: TimeInterval = CredentialStatusRegistry.defaultMaximumAge
    ) async -> GroupCredentialStatus {
        await check(
            credential, presentedByDID: requesterDID(requester), requirement: requirement,
            registry: registry, now: now, maximumAge: maximumAge)
    }

    /// As `check(_:presentedBy:requirement:...)`, for a requester known by
    /// its did:key. Nil, or anything that is not a did:key, is never the
    /// subject of a credential.
    public static func check(
        _ credential: VCClaim,
        presentedByDID requesterDID: String?,
        requirement: GroupRoleRequirement,
        registry: CredentialStatusRegistry = .shared,
        now: Date = Date(),
        maximumAge: TimeInterval = CredentialStatusRegistry.defaultMaximumAge
    ) async -> GroupCredentialStatus {
        let held: Held
        switch await examine(
            credential, anchor: requirement.anchor, issuerDID: requirement.issuerDID,
            presented: Presented(requesterDID: requesterDID, requirement: requirement), now: now) {
        case .failed(let status): return status
        case .held(let found): held = found
        }
        let detail = await registry.statusDetail(
            issuerDID: requirement.issuerDID, credentialID: credential.id, now: now, maximumAge: maximumAge)
        return held.decide(detail, anchor: requirement.anchor, at: now)
    }

    /// The same check inside an Agreement condition: the requester is the
    /// context's identity, and `presented` is the value the condition read
    /// (a `verifiableCredential`, a credential object, or its JSON bytes).
    /// No identity is `subjectMismatch`; a value that is no credential is
    /// `notARoleCredential`. `conditionState` of the answer is what the
    /// condition returns.
    public static func check(
        _ presented: ValueType?,
        in context: ConnectContext,
        requirement: GroupRoleRequirement,
        registry: CredentialStatusRegistry = .shared,
        now: Date = Date(),
        maximumAge: TimeInterval = CredentialStatusRegistry.defaultMaximumAge
    ) async -> GroupCredentialStatus {
        guard let credential = credential(from: presented) else {
            return GroupCredentialStatus(decision: .notARoleCredential, checkedAt: now)
        }
        guard let requester = context.identity else {
            return GroupCredentialStatus(decision: .subjectMismatch, credentialID: credential.id, checkedAt: now)
        }
        return await check(
            credential, presentedBy: requester, requirement: requirement,
            registry: registry, now: now, maximumAge: maximumAge)
    }

    /// Checks the credential as `check(_:presentedBy:requirement:...)` does
    /// and runs `write` only when it is valid, with the status lookup and
    /// `write` as one step: no status list can be accepted, and so no
    /// revocation can land, between the decision and the end of `write`.
    /// The clock for `validUntil` and for the mirror's age is read inside
    /// that step.
    ///
    /// `write` runs synchronously in the caller's own isolation: on the
    /// caller's actor, or in the cell method that calls it. It can change
    /// that actor's or cell's state directly:
    ///
    /// ```swift
    /// actor StaffBook {
    ///     var staff: Set<String> = []
    ///     func add(_ id: String, credential: VCClaim, requester: Identity,
    ///              requirement: GroupRoleRequirement) async throws {
    ///         try await GroupCredentialStatusCheck.performIfValid(
    ///             credential, presentedBy: requester, requirement: requirement
    ///         ) { _ in self.staff.insert(id) }
    ///     }
    /// }
    /// ```
    ///
    /// `write` should be short and must not wait for anything: every list
    /// offered to `registry` meanwhile waits for it.
    ///
    /// Throws `GroupCredentialNotValid` with the decision when the
    /// credential is not valid; `write` was then not run. An error `write`
    /// throws is rethrown.
    public static func performIfValid<T>(
        _ credential: VCClaim,
        presentedBy requester: Identity,
        requirement: GroupRoleRequirement,
        registry: CredentialStatusRegistry = .shared,
        maximumAge: TimeInterval = CredentialStatusRegistry.defaultMaximumAge,
        isolation: isolated (any Actor)? = #isolation,
        _ write: (GroupCredentialStatus) throws -> T
    ) async throws -> T {
        let held: Held
        switch await examine(
            credential, anchor: requirement.anchor, issuerDID: requirement.issuerDID,
            presented: Presented(requesterDID: requesterDID(requester), requirement: requirement), now: Date()) {
        case .failed(let status): throw GroupCredentialNotValid(status: status)
        case .held(let found): held = found
        }
        // Back in the caller's isolation, with no await from here to the end
        // of `write`.
        let anchor = requirement.anchor
        return try registry.withFencedStatusDetail(
            issuerDID: requirement.issuerDID, credentialID: credential.id, maximumAge: maximumAge
        ) { detail, instant in
            let status = held.decide(detail, anchor: anchor, at: instant)
            guard status.isValid else { throw GroupCredentialNotValid(status: status) }
            return try write(status)
        }
    }

    /// The credential in a presented value: a `verifiableCredential`, an
    /// object that decodes as one, or the JSON bytes of one. Nil otherwise.
    public static func credential(from value: ValueType?) -> VCClaim? {
        switch value {
        case .verifiableCredential(let claim)?:
            return claim
        case .object(let object)?:
            guard let data = try? JSONEncoder().encode(ValueType.object(object)) else { return nil }
            return try? JSONDecoder().decode(VCClaim.self, from: data)
        case .data(let data)?:
            return try? JSONDecoder().decode(VCClaim.self, from: data)
        default:
            return nil
        }
    }

    // MARK: The parts

    /// The requester and what the operation needs, when the check is for
    /// an operation.
    private struct Presented {
        var requesterDID: String?
        var requirement: GroupRoleRequirement
    }

    /// What the credential itself says, once it has passed every check that
    /// needs no mirror.
    private struct Held: Sendable {
        var credentialID: String
        var end: Date
        var issuance: Date

        /// The decision at `instant` on the mirror's `detail`.
        func decide(_ detail: CredentialStatusDetail, anchor: GroupAnchor, at instant: Date) -> GroupCredentialStatus {
            func answer(_ decision: GroupCredentialStatusDecision, _ detail: CredentialStatusDetail? = nil) -> GroupCredentialStatus {
                GroupCredentialStatus(
                    decision: decision, sequence: detail?.sequence, age: detail?.age,
                    credentialID: credentialID, checkedAt: instant)
            }
            guard instant <= end else {
                return answer(.expired)
            }
            guard issuance <= instant.addingTimeInterval(GroupCredentialStatusCheck.issuanceClockAllowance) else {
                return answer(.notYetValid)
            }
            guard let listAnchor = detail.organizationAnchorID else {
                return answer(.unknown, detail)
            }
            guard listAnchor == anchor.id else {
                return answer(.anchorMismatch, detail)
            }
            switch detail.decision {
            case .valid: return answer(.valid, detail)
            case .revoked: return answer(.revoked, detail)
            case .unknown: return answer(.unknown, detail)
            }
        }
    }

    private enum Examined {
        case failed(GroupCredentialStatus)
        case held(Held)
    }

    /// Every check that needs no mirror, except the clock: shape, anchor,
    /// issuer and signature, and for an operation subject, type and role.
    private static func examine(
        _ credential: VCClaim,
        anchor: GroupAnchor,
        issuerDID: String,
        presented: Presented?,
        now: Date
    ) async -> Examined {
        func failed(_ decision: GroupCredentialStatusDecision) -> Examined {
            .failed(GroupCredentialStatus(
                decision: decision,
                credentialID: credential.id.isEmpty ? nil : credential.id,
                checkedAt: now))
        }
        guard credential.type.contains(OrganizationRoleCredential.genericType),
              credential.id.isEmpty == false else {
            return failed(.notARoleCredential)
        }
        guard case .string(let organization)? = credential.credentialSubject[OrganizationRoleCredential.Field.organization],
              organization == anchor.id else {
            return failed(.anchorMismatch)
        }
        guard issuer(of: credential) == issuerDID,
              let material = try? DIDKeyParser.extractPublicKeyAndDID(from: issuerDID),
              (try? await credential.verify(issuer: material.publicKey, curveType: material.curveType)) == true else {
            return failed(.issuerMismatch)
        }
        // Read after the signature, so every field below is the issuer's.
        if let presented {
            guard let requesterDID = presented.requesterDID,
                  case .string(let subject)? = credential.credentialSubject["id"],
                  subject == requesterDID else {
                return failed(.subjectMismatch)
            }
            if let type = presented.requirement.credentialType, credential.type.contains(type) == false {
                return failed(.credentialTypeMismatch)
            }
            guard case .string(let role)? = credential.credentialSubject[OrganizationRoleCredential.Field.role],
                  role == presented.requirement.role else {
                return failed(.roleMismatch)
            }
        }
        guard case .string(let until)? = credential.credentialSubject[OrganizationRoleCredential.Field.validUntil],
              let end = validUntil(until) else {
            return failed(.notARoleCredential)
        }
        return .held(Held(credentialID: credential.id, end: end, issuance: credential.issuanceDate))
    }

    /// The requester's did:key, or nil when it has none.
    static func requesterDID(_ requester: Identity) -> String? {
        guard let did = try? requester.did(), did.hasPrefix("did:key:") else { return nil }
        return did
    }

    /// The last instant `text` allows. ISO 8601 with a time is taken as it
    /// is. A bare date (`2027-06-30`) names no time zone, and is taken as
    /// the first instant of that day in UTC: a bare date never lets a role
    /// run past the day it names. Anything else is not read.
    static func validUntil(_ text: String) -> Date? {
        if let instant = ISO8601DateFormatter().date(from: text) {
            return instant
        }
        let day = ISO8601DateFormatter()
        day.formatOptions = [.withFullDate]
        return day.date(from: text)
    }

    private static func issuer(of credential: VCClaim) -> String? {
        switch credential.issuer {
        case .reference(let did):
            return did
        case .embedded(let object):
            if case .string(let did)? = object["id"] { return did }
            return nil
        }
    }
}
