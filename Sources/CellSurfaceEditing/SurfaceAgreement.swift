// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import CellBase

/// A person in a surface's agreement and log: identity UUID and signing key.
/// Both must match, so a new key under a known UUID gets no rights.
public struct SurfaceActor: Codable, Hashable, Sendable {
    public var identityUUID: String
    public var signingKeyFingerprint: String

    public init(identityUUID: String, signingKeyFingerprint: String) {
        self.identityUUID = identityUUID
        self.signingKeyFingerprint = signingKeyFingerprint
    }

    /// Nil when the identity has no signing key. The caller must already have
    /// authenticated the requester; this only names it.
    public init?(_ identity: Identity) {
        guard let fingerprint = identity.signingPublicKeyFingerprint else { return nil }
        self.init(identityUUID: identity.uuid, signingKeyFingerprint: fingerprint)
    }
}

/// Who must approve a change before it can be published.
public enum SurfaceApprovalRule: Codable, Equatable, Sendable {
    /// So many of the approvers, their own changes included.
    case quorum(OwnerQuorum)
    /// Every author of the change needs an approval from someone else.
    case another

    public static let one = SurfaceApprovalRule.quorum(.one)
    public static let all = SurfaceApprovalRule.quorum(.all)
    public static func atLeast(_ minimum: Int) -> SurfaceApprovalRule { .quorum(.atLeast(minimum)) }

    func isSatisfied(authors: Set<SurfaceActor>, approvals: Set<SurfaceActor>, approvers: Set<SurfaceActor>) -> Bool {
        let valid = approvals.intersection(approvers)
        switch self {
        case .quorum(let quorum):
            guard let required = quorum.required(ownerCount: approvers.count) else { return false }
            return valid.count >= required
        case .another:
            return authors.isEmpty == false && authors.allSatisfy { author in valid.contains { $0 != author } }
        }
    }
}

/// Data of this kind counts as confirmed only after validation and approval.
public struct ValidatedApprovalCondition: Codable, Equatable, Sendable {
    public var dataKind: String
    public var rule: SurfaceApprovalRule

    public init(dataKind: String, rule: SurfaceApprovalRule) {
        self.dataKind = dataKind
        self.rule = rule
    }
}

/// Records of this kind must be kept. Applies to everyone, the owner included.
public struct RetentionCondition: Codable, Equatable, Sendable {
    public enum Start: String, Codable, Sendable {
        case recordDate
        /// The end of the calendar year the record belongs to.
        case endOfYear
    }

    public var recordKind: String
    public var years: Int
    public var start: Start
    public var timeZoneIdentifier: String
    public var reason: String

    public init(recordKind: String, years: Int, start: Start, timeZoneIdentifier: String, reason: String) {
        self.recordKind = recordKind
        self.years = years
        self.start = start
        self.timeZoneIdentifier = timeZoneIdentifier
        self.reason = reason
    }

    /// The first moment the record may be deleted, or nil if it cannot be computed.
    public func deletableFrom(recordDate: Date) -> Date? {
        guard years > 0, let zone = TimeZone(identifier: timeZoneIdentifier) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        switch start {
        case .recordDate:
            return calendar.date(byAdding: .year, value: years, to: recordDate)
        case .endOfYear:
            let year = calendar.component(.year, from: recordDate)
            return calendar.date(from: DateComponents(year: year + 1 + years, month: 1, day: 1))
        }
    }
}

public enum SurfaceAgreementError: Error, Equatable, Sendable {
    case noEditors
    case noApprovers
    case ruleCannotBeMet(String)
    case duplicateCondition(String)
    case invalidRetention(String)
}

/// Who may change a surface, who may approve it, and what the data on it requires.
/// It is data: another composition needs no new code.
public struct SurfaceAgreement: Codable, Equatable, Sendable {
    public var editors: Set<SurfaceActor>
    public var approvers: Set<SurfaceActor>
    public var publishing: SurfaceApprovalRule
    /// How many approvers it takes to change this agreement. The owner can always do it alone.
    public var governance: OwnerQuorum
    public var validatedApprovals: [ValidatedApprovalCondition]
    public var retentions: [RetentionCondition]

    public init(
        editors: Set<SurfaceActor>,
        approvers: Set<SurfaceActor>,
        publishing: SurfaceApprovalRule = .one,
        governance: OwnerQuorum = .one,
        validatedApprovals: [ValidatedApprovalCondition] = [],
        retentions: [RetentionCondition] = []
    ) {
        self.editors = editors
        self.approvers = approvers
        self.publishing = publishing
        self.governance = governance
        self.validatedApprovals = validatedApprovals
        self.retentions = retentions
    }

    /// What applies until the owner decides something else.
    public static func ownerAlone(_ owner: SurfaceActor) -> SurfaceAgreement {
        SurfaceAgreement(editors: [owner], approvers: [owner])
    }

    /// Refuses an agreement nobody could act under.
    public func validate() throws {
        guard editors.isEmpty == false else { throw SurfaceAgreementError.noEditors }
        guard approvers.isEmpty == false else { throw SurfaceAgreementError.noApprovers }
        try check(publishing, name: "publishing")
        guard governance.required(ownerCount: approvers.count) != nil else {
            throw SurfaceAgreementError.ruleCannotBeMet("governance")
        }
        var kinds = Set<String>()
        for condition in validatedApprovals {
            guard kinds.insert(condition.dataKind).inserted else {
                throw SurfaceAgreementError.duplicateCondition(condition.dataKind)
            }
            try check(condition.rule, name: condition.dataKind)
        }
        kinds = []
        for retention in retentions {
            guard kinds.insert(retention.recordKind).inserted else {
                throw SurfaceAgreementError.duplicateCondition(retention.recordKind)
            }
            guard retention.deletableFrom(recordDate: Date(timeIntervalSince1970: 0)) != nil,
                  retention.reason.isEmpty == false else {
                throw SurfaceAgreementError.invalidRetention(retention.recordKind)
            }
        }
    }

    private func check(_ rule: SurfaceApprovalRule, name: String) throws {
        let canBeMet: Bool
        switch rule {
        case .quorum(let quorum): canBeMet = quorum.required(ownerCount: approvers.count) != nil
        case .another: canBeMet = editors.allSatisfy { editor in approvers.contains { $0 != editor } }
        }
        guard canBeMet else { throw SurfaceAgreementError.ruleCannotBeMet(name) }
    }
}

/// Whether changed data of a kind may be shown as confirmed.
public enum DataConfirmation: Equatable, Sendable {
    case confirmed
    case validationMissing
    case approvalMissing
}

public extension SurfaceAgreement {
    /// `validated` is the result of the host's own check of the exact value being
    /// approved. A changed value starts over with no validation and no approvals.
    func confirmation(
        dataKind: String,
        author: SurfaceActor,
        validated: Bool,
        approvals: Set<SurfaceActor>
    ) -> DataConfirmation {
        guard let condition = validatedApprovals.first(where: { $0.dataKind == dataKind }) else { return .confirmed }
        guard validated else { return .validationMissing }
        return condition.rule.isSatisfied(authors: [author], approvals: approvals, approvers: approvers)
            ? .confirmed : .approvalMissing
    }
}

public enum DeletionDecision: Equatable, Sendable {
    case allowed
    /// Kept until this moment, for everyone.
    case retained(until: Date, reason: String)
}
