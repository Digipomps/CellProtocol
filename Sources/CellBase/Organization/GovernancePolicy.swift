// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

// purpose://candidate.entitetsdata.organization-acts-through-mandated-persons
//
// A person entity is sealed to the identity that started it (EntityGenesis).
// An organization entity is sealed to a signed GovernancePolicy instead: who the
// members are, which roles they hold, and which combinations of roles may bind
// the organization for which actions. The policy mirrors the legal structure
// ("styrets leder alene, eller to styremedlemmer i fellesskap") as data, so a
// board change is a new policy version, never a new organization key.
//
// Design: Docs/Organization_Entities_and_Group_Signing_NO.md

public enum EntityKind: String, Codable, Sendable {
    case person
    case organization
}

/// Open set of roles so a policy can carry roles this build does not know.
/// Unknown roles never satisfy a clause; they are only carried.
///
/// A group's roles are ids that mean nothing (`GroupIdentifier`); which one
/// owns the group and which one a membership credential carries is said by
/// the policy (`GovernancePolicy.ownerRoleID`, `memberRoleID`), never by a
/// word this code knows.
public struct OrganizationRole: RawRepresentable, Codable, Hashable, Sendable {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    // Roles of a legal organization's board. No group template uses them.
    public static let chair = OrganizationRole(rawValue: "chair")
    public static let boardMember = OrganizationRole(rawValue: "boardMember")
    public static let ceo = OrganizationRole(rawValue: "ceo")
    public static let procurist = OrganizationRole(rawValue: "procurist")
}

public struct OrganizationMember: Codable, Equatable, Sendable {
    /// The person's domain-scoped identity, never the person's whole entity.
    public var identity: IdentityPublicKeyDescriptor
    public var roles: [OrganizationRole]
    public var validFrom: String
    public var validUntil: String?

    public init(
        identity: IdentityPublicKeyDescriptor,
        roles: [OrganizationRole],
        validFrom: String,
        validUntil: String? = nil
    ) {
        self.identity = identity
        self.roles = roles
        self.validFrom = validFrom
        self.validUntil = validUntil
    }
}

public struct MonetaryAmount: Codable, Equatable, Sendable {
    /// Minor units (øre, cents) so no floating point reaches a signing rule.
    public var minorUnits: Int
    public var currency: String

    public init(minorUnits: Int, currency: String) {
        self.minorUnits = minorUnits
        self.currency = currency
    }
}

public struct ActionLimits: Codable, Equatable, Sendable {
    public var maxAmount: MonetaryAmount?

    public init(maxAmount: MonetaryAmount? = nil) {
        self.maxAmount = maxAmount
    }
}

/// "At least `minimum` distinct members holding `role`."
public struct RoleCount: Codable, Equatable, Sendable {
    public var role: OrganizationRole
    public var minimum: Int

    public init(role: OrganizationRole, minimum: Int) {
        self.role = role
        self.minimum = minimum
    }
}

/// All requirements must hold. With `distinctPersons`, one member can satisfy
/// at most one requirement, so a chair who is also a board member does not
/// satisfy "chair and one board member" alone.
public struct ApprovalClause: Codable, Equatable, Sendable {
    public var requirements: [RoleCount]
    public var distinctPersons: Bool

    public init(requirements: [RoleCount], distinctPersons: Bool = true) {
        self.requirements = requirements
        self.distinctPersons = distinctPersons
    }
}

public struct SigningRule: Codable, Equatable, Sendable {
    public var ruleID: String
    /// One clause is enough.
    public var anyOf: [ApprovalClause]
    public var actionClasses: [String]
    public var excludedActions: [String]
    public var limits: ActionLimits?
    public var requiresFreshAuth: Bool

    public init(
        ruleID: String,
        anyOf: [ApprovalClause],
        actionClasses: [String],
        excludedActions: [String] = [],
        limits: ActionLimits? = nil,
        requiresFreshAuth: Bool = false
    ) {
        self.ruleID = ruleID
        self.anyOf = anyOf
        self.actionClasses = actionClasses
        self.excludedActions = excludedActions
        self.limits = limits
        self.requiresFreshAuth = requiresFreshAuth
    }
}

public struct PolicyEvidenceReference: Codable, Equatable, Sendable {
    public var kind: String
    public var reference: String

    public init(kind: String, reference: String) {
        self.kind = kind
        self.reference = reference
    }
}

public struct GovernancePolicy: Codable, Equatable, Sendable, CanonicalPayloadSignable {
    public var policyID: String
    public var version: Int
    public var previousPolicyHash: Data?
    public var members: [OrganizationMember]
    public var rules: [SigningRule]
    /// The rule an amendment of this policy must satisfy.
    public var amendmentRuleID: String
    /// The role whose holders own the group: they are let into the group
    /// cell and are the owners every surface and summary names. An id that
    /// means nothing; held by at least one member and required by the
    /// amendment rule. Changes only with `policy.amend`.
    /// purpose://candidate.informasjonssystemer-gruppeentitet.role-node
    public var ownerRoleID: OrganizationRole
    /// The role a membership credential carries. Required when a rule covers
    /// `membership.*`. Held by credential holders, never by policy members,
    /// so it never appears in a `RoleCount` and never approves anything.
    /// Changes only with `policy.amend`.
    public var memberRoleID: OrganizationRole?
    public var evidence: [PolicyEvidenceReference]
    public var validFrom: String

    public init(
        policyID: String,
        version: Int,
        previousPolicyHash: Data? = nil,
        members: [OrganizationMember],
        rules: [SigningRule],
        amendmentRuleID: String,
        ownerRoleID: OrganizationRole,
        memberRoleID: OrganizationRole? = nil,
        evidence: [PolicyEvidenceReference] = [],
        validFrom: String
    ) {
        self.policyID = policyID
        self.version = version
        self.previousPolicyHash = previousPolicyHash
        self.members = members
        self.rules = rules
        self.amendmentRuleID = amendmentRuleID
        self.ownerRoleID = ownerRoleID
        self.memberRoleID = memberRoleID
        self.evidence = evidence
        self.validFrom = validFrom
    }

    public func canonicalPayloadData() throws -> Data {
        try CanonicalPayloadEncoder.data(for: self)
    }

    public func policyHash() throws -> Data {
        OrganizationHashing.sha256(try canonicalPayloadData())
    }

    /// The rule with this id. Ids are unique in a valid policy.
    public func rule(id: String) -> SigningRule? {
        rules.first { $0.ruleID == id }
    }

    /// Every rule that covers `actionClass`, in policy order, by the filter
    /// the evaluator uses: the class itself or the wildcard. A surface shows
    /// all of them, since any one of them may bind the group.
    /// purpose://candidate.informasjonssystemer-gruppeentitet.quorum-per-access
    public func rules(covering actionClass: String) -> [SigningRule] {
        rules.filter { GovernancePolicyEvaluator.covers($0, actionClass: actionClass) }
    }

    /// Owners in this policy version: the members holding `ownerRoleID`.
    public var owners: [IdentityPublicKeyDescriptor] {
        members.filter { $0.roles.contains(ownerRoleID) }.map(\.identity)
    }

    /// True when a rule names a `membership.*` action class. A wildcard
    /// rule does not count: it admits no member, since the vault signs a
    /// membership credential only with the policy's `memberRoleID`.
    public var coversMembership: Bool {
        rules.contains { rule in
            rule.actionClasses.contains { $0.hasPrefix(Self.membershipActionPrefix) }
        }
    }

    static let membershipActionPrefix = "membership."

    /// Fails closed on a policy that does not say, in ids of the right
    /// format, who owns the group and which role a member holds.
    ///
    /// - every role id (members, role counts, `ownerRoleID`, `memberRoleID`)
    ///   is a `GroupIdentifier`;
    /// - every rule id is a `GroupIdentifier` and used once;
    /// - `ownerRoleID` is held by at least one member and required by a
    ///   role count in the rule `amendmentRuleID` names;
    /// - `memberRoleID` is present when a rule covers `membership.*`; when
    ///   present it differs from `ownerRoleID` and from every role a role
    ///   count requires.
    ///
    /// Role ids need not be in the group's catalogue: the catalogue is group
    /// state outside the policy hash.
    public func validate() throws {
        for role in members.flatMap(\.roles) where GroupIdentifier.isValid(role.rawValue) == false {
            throw GovernancePolicyValidationError.invalidRoleID(role.rawValue)
        }
        let counted = rules.flatMap { $0.anyOf.flatMap { $0.requirements.map(\.role) } }
        for role in counted where GroupIdentifier.isValid(role.rawValue) == false {
            throw GovernancePolicyValidationError.invalidRoleID(role.rawValue)
        }
        guard GroupIdentifier.isValid(ownerRoleID.rawValue) else {
            throw GovernancePolicyValidationError.invalidRoleID(ownerRoleID.rawValue)
        }
        var ruleIDs = Set<String>()
        for rule in rules {
            guard GroupIdentifier.isValid(rule.ruleID) else {
                throw GovernancePolicyValidationError.invalidRuleID(rule.ruleID)
            }
            guard ruleIDs.insert(rule.ruleID).inserted else {
                throw GovernancePolicyValidationError.duplicateRuleID(rule.ruleID)
            }
        }
        guard members.contains(where: { $0.roles.contains(ownerRoleID) }) else {
            throw GovernancePolicyValidationError.ownerRoleNotHeld
        }
        guard let amendmentRule = rule(id: amendmentRuleID) else {
            throw GovernancePolicyValidationError.amendmentRuleMissing
        }
        guard amendmentRule.anyOf.contains(where: { $0.requirements.contains { $0.role == ownerRoleID } }) else {
            throw GovernancePolicyValidationError.ownerRoleNotRequiredByAmendmentRule
        }
        guard let memberRoleID else {
            guard coversMembership == false else { throw GovernancePolicyValidationError.memberRoleMissing }
            return
        }
        guard GroupIdentifier.isValid(memberRoleID.rawValue) else {
            throw GovernancePolicyValidationError.invalidRoleID(memberRoleID.rawValue)
        }
        guard memberRoleID != ownerRoleID else { throw GovernancePolicyValidationError.memberRoleIsOwnerRole }
        guard counted.contains(memberRoleID) == false else {
            throw GovernancePolicyValidationError.memberRoleApproves
        }
    }
}

/// Why a policy was refused. Genesis, every amendment and every template
/// builder check it.
public enum GovernancePolicyValidationError: Error, Equatable, Sendable {
    /// A role id that is not a `GroupIdentifier`.
    case invalidRoleID(String)
    /// No member holds `ownerRoleID`.
    case ownerRoleNotHeld
    /// A rule id that is not a `GroupIdentifier`.
    case invalidRuleID(String)
    /// Two rules with the same id: `amendmentRuleID` would not say which.
    case duplicateRuleID(String)
    /// `amendmentRuleID` names no rule of the policy.
    case amendmentRuleMissing
    /// The amendment rule has no role count for `ownerRoleID`.
    case ownerRoleNotRequiredByAmendmentRule
    /// A rule covers `membership.*` and the policy names no `memberRoleID`.
    case memberRoleMissing
    case memberRoleIsOwnerRole
    /// `memberRoleID` is required by a role count, so it would approve.
    case memberRoleApproves

    public var reasonCode: String {
        switch self {
        case .invalidRoleID: return "invalid_role_id"
        case .ownerRoleNotHeld: return "owner_role_not_held"
        case .invalidRuleID: return "invalid_rule_id"
        case .duplicateRuleID: return "duplicate_rule_id"
        case .amendmentRuleMissing: return "amendment_rule_missing"
        case .ownerRoleNotRequiredByAmendmentRule: return "owner_role_not_required_by_amendment_rule"
        case .memberRoleMissing: return "member_role_missing"
        case .memberRoleIsOwnerRole: return "member_role_is_owner_role"
        case .memberRoleApproves: return "member_role_approves"
        }
    }
}

public extension GovernancePolicy {
    /// The one rule of `soleProprietorship`: an id that means nothing.
    static let soleProprietorshipRuleID = "n4tdhqbhkxc3"

    /// Enkeltpersonforetak: the owner alone binds the organization. The
    /// owner role is the caller's id, from the definition or the catalogue.
    static func soleProprietorship(
        policyID: String,
        owner: IdentityPublicKeyDescriptor,
        ownerRoleID: OrganizationRole,
        validFrom: String
    ) throws -> GovernancePolicy {
        let policy = GovernancePolicy(
            policyID: policyID,
            version: 1,
            members: [OrganizationMember(identity: owner, roles: [ownerRoleID], validFrom: validFrom)],
            rules: [
                SigningRule(
                    ruleID: soleProprietorshipRuleID,
                    anyOf: [ApprovalClause(requirements: [RoleCount(role: ownerRoleID, minimum: 1)])],
                    actionClasses: ["*"]
                )
            ],
            amendmentRuleID: soleProprietorshipRuleID,
            ownerRoleID: ownerRoleID,
            validFrom: validFrom
        )
        try policy.validate()
        return policy
    }
}
