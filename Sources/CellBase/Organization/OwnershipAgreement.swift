// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

// purpose://candidate.informasjonssystemer-gruppeentitet.ownership-agreement
//
// A group entity owned by a few people (an owner group) needs to say which
// actions one owner may take alone and which need more of them. That is an
// ownership agreement, and it is data: the agreement only builds the signing
// rules of a GovernancePolicy, so changing it is a new policy version approved
// under the rule the current policy names for amendments. No code decides it.

/// The action classes an owner-group policy governs.
public enum OrganizationActionClass {
    /// Issue a role credential (student, researcher, supervisor, …).
    public static let roleIssue = "role.issue"
    /// Revoke an issued role credential.
    public static let roleRevoke = "role.revoke"
    /// Publish a new signed status list for issued roles.
    public static let roleStatusPublish = "role.status.publish"
    /// Replace the governance policy (owners, roles, rules, the agreement itself).
    public static let policyAmend = "policy.amend"

    public static let roleActions = [roleIssue, roleRevoke, roleStatusPublish]
    /// Admit a member: sign a membership credential (the policy's `memberRoleID`).
    /// Separate from `role.issue` so a moderator can admit members without
    /// being able to give any other role (purpose://candidate.medlemsbevis-gruppe.moderator-admits).
    public static let membershipAdmit = "membership.admit"
    /// Revoke membership credentials, and only those.
    public static let membershipRevoke = "membership.revoke"

    public static let membershipActions = [membershipAdmit, membershipRevoke]
}

/// How many distinct owners an action needs.
public struct OwnerQuorum: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        /// Any one owner.
        case one
        /// Every owner in the policy version that is being acted under.
        case all
        /// At least `minimum` distinct owners.
        case atLeast
    }

    public var kind: Kind
    public var minimum: Int?

    public init(kind: Kind, minimum: Int? = nil) {
        self.kind = kind
        self.minimum = minimum
    }

    public static let one = OwnerQuorum(kind: .one)
    public static let all = OwnerQuorum(kind: .all)
    public static func atLeast(_ minimum: Int) -> OwnerQuorum { OwnerQuorum(kind: .atLeast, minimum: minimum) }

    /// The number of owners this quorum needs among `ownerCount` owners, or nil
    /// when it cannot be met (fails closed instead of silently lowering it).
    public func required(ownerCount: Int) -> Int? {
        guard ownerCount >= 1 else { return nil }
        switch kind {
        case .one:
            return 1
        case .all:
            return ownerCount
        case .atLeast:
            guard let minimum, minimum >= 1, minimum <= ownerCount else { return nil }
            return minimum
        }
    }
}

public enum OwnershipAgreementError: Error, Equatable, Sendable {
    case noOwners
    case duplicateOwner(String)
    case duplicateModerator(String)
    case quorumCannotBeMet(rule: String, ownerCount: Int)
    /// A group that admits members needs a moderator role and a member role.
    case membershipRolesMissing
    case moderatorRoleIsOwnerRole
    case invalidPolicy(GovernancePolicyValidationError)
}

public struct OwnershipAgreement: Codable, Equatable, Sendable {
    /// The rule that decides role issue and revocation. An id, never shown:
    /// a surface says it through `GroupMessageCode.ruleRoles`.
    public static let rolesRuleID = "roles"
    /// The rule that decides owners and policy amendments. An id, never
    /// shown: a surface says it through `GroupMessageCode.ruleGovernance`.
    public static let governanceRuleID = "governance"
    /// The rule that admits and revokes members, present only in a policy
    /// that admits members: moderators alone, or owners by the roles
    /// quorum. An id, never shown: a surface says it through
    /// `GroupMessageCode.ruleMembership`.
    public static let membershipRuleID = "membership"
    /// Evidence kind that records which template built a policy version.
    public static let evidenceKind = "ownershipAgreement"

    /// A stable name so surfaces can show which template is in force.
    public var templateID: String
    public var roles: OwnerQuorum
    public var governance: OwnerQuorum

    public init(templateID: String, roles: OwnerQuorum, governance: OwnerQuorum) {
        self.templateID = templateID
        self.roles = roles
        self.governance = governance
    }

    /// Roles: one owner. Governance: all owners. The starting agreement for
    /// Informasjonssystemer (Kjetil 2026-11-18).
    public static let rolesOneGovernanceAll = OwnershipAgreement(templateID: "roles-one-governance-all", roles: .one, governance: .all)
    /// Everything needs two owners.
    public static let allTwo = OwnershipAgreement(templateID: "all-two", roles: .atLeast(2), governance: .atLeast(2))
    /// Any one owner may do anything.
    public static let oneAlone = OwnershipAgreement(templateID: "one-alone", roles: .one, governance: .one)
    /// Two owners for everything; meant for three owners.
    public static let twoOfThree = OwnershipAgreement(templateID: "two-of-three", roles: .atLeast(2), governance: .atLeast(2))

    public static let templates = [rolesOneGovernanceAll, allTwo, oneAlone, twoOfThree]

    /// The signing rules this agreement stands for, for `ownerCount` owners
    /// holding `ownerRoleID`. With a `moderatorRoleID` a third rule lets one
    /// moderator, or the owners by the roles quorum, admit and revoke
    /// members. Without it the group admits no members. The role ids are the
    /// caller's, from the definition or the catalogue: no template knows a
    /// role by its word.
    public func signingRules(
        ownerCount: Int,
        ownerRoleID: OrganizationRole,
        moderatorRoleID: OrganizationRole? = nil
    ) throws -> [SigningRule] {
        guard let rolesRequired = roles.required(ownerCount: ownerCount) else {
            throw OwnershipAgreementError.quorumCannotBeMet(rule: Self.rolesRuleID, ownerCount: ownerCount)
        }
        guard let governanceRequired = governance.required(ownerCount: ownerCount) else {
            throw OwnershipAgreementError.quorumCannotBeMet(rule: Self.governanceRuleID, ownerCount: ownerCount)
        }
        return [
            SigningRule(
                ruleID: Self.rolesRuleID,
                anyOf: [ApprovalClause(requirements: [RoleCount(role: ownerRoleID, minimum: rolesRequired)])],
                actionClasses: OrganizationActionClass.roleActions
            ),
            SigningRule(
                ruleID: Self.governanceRuleID,
                anyOf: [ApprovalClause(requirements: [RoleCount(role: ownerRoleID, minimum: governanceRequired)])],
                actionClasses: [OrganizationActionClass.policyAmend]
            ),
        ] + (moderatorRoleID.map { moderatorRoleID in [
            SigningRule(
                ruleID: Self.membershipRuleID,
                anyOf: [
                    ApprovalClause(requirements: [RoleCount(role: moderatorRoleID, minimum: 1)]),
                    ApprovalClause(requirements: [RoleCount(role: ownerRoleID, minimum: rolesRequired)]),
                ],
                actionClasses: OrganizationActionClass.membershipActions
            ),
        ] } ?? [])
    }
}

public extension GovernancePolicy {
    /// A policy for a group owned by `owners`, with the signing rules of
    /// `agreement`. Amendments use the governance rule.
    ///
    /// The role ids come from the caller (the definition or the catalogue).
    /// A group that admits members (`admitsMembers`, or any moderator) needs
    /// `moderatorRoleID` and `memberRoleID`; the policy then says which role
    /// a membership credential carries.
    static func ownerGroup(
        policyID: String,
        version: Int = 1,
        previousPolicyHash: Data? = nil,
        owners: [IdentityPublicKeyDescriptor],
        agreement: OwnershipAgreement,
        ownerRoleID: OrganizationRole,
        moderatorRoleID: OrganizationRole? = nil,
        memberRoleID: OrganizationRole? = nil,
        evidence: [PolicyEvidenceReference] = [],
        validFrom: String,
        ownerValidFrom: [String: String] = [:],
        moderators: [IdentityPublicKeyDescriptor] = [],
        admitsMembers: Bool = false
    ) throws -> GovernancePolicy {
        guard owners.isEmpty == false else { throw OwnershipAgreementError.noOwners }
        var seen = Set<String>()
        for owner in owners where seen.insert(owner.uuid).inserted == false {
            throw OwnershipAgreementError.duplicateOwner(owner.uuid)
        }
        var seenModerators = Set<String>()
        for moderator in moderators where seenModerators.insert(moderator.uuid).inserted == false {
            throw OwnershipAgreementError.duplicateModerator(moderator.uuid)
        }
        let admits = admitsMembers || moderators.isEmpty == false
        var membershipRoles: (moderator: OrganizationRole, member: OrganizationRole)?
        if admits {
            guard let moderatorRoleID, let memberRoleID else { throw OwnershipAgreementError.membershipRolesMissing }
            guard moderatorRoleID != ownerRoleID else { throw OwnershipAgreementError.moderatorRoleIsOwnerRole }
            membershipRoles = (moderatorRoleID, memberRoleID)
        }
        // An owner who is also a moderator is one member with both roles.
        var members = owners.map { owner -> OrganizationMember in
            var roles = [ownerRoleID]
            if let membershipRoles, seenModerators.contains(owner.uuid) { roles.append(membershipRoles.moderator) }
            return OrganizationMember(identity: owner, roles: roles, validFrom: ownerValidFrom[owner.uuid] ?? validFrom)
        }
        if let membershipRoles {
            members += moderators.filter { seen.contains($0.uuid) == false }.map {
                OrganizationMember(identity: $0, roles: [membershipRoles.moderator],
                                   validFrom: ownerValidFrom[$0.uuid] ?? validFrom)
            }
        }
        let policy = GovernancePolicy(
            policyID: policyID,
            version: version,
            previousPolicyHash: previousPolicyHash,
            members: members,
            rules: try agreement.signingRules(ownerCount: owners.count, ownerRoleID: ownerRoleID,
                                              moderatorRoleID: membershipRoles?.moderator),
            amendmentRuleID: OwnershipAgreement.governanceRuleID,
            ownerRoleID: ownerRoleID,
            memberRoleID: membershipRoles?.member,
            evidence: [PolicyEvidenceReference(kind: OwnershipAgreement.evidenceKind, reference: agreement.templateID)] + evidence,
            validFrom: validFrom
        )
        do {
            try policy.validate()
        } catch let error as GovernancePolicyValidationError {
            throw OwnershipAgreementError.invalidPolicy(error)
        }
        return policy
    }

    /// Moderators in this policy version: members who hold a role, other
    /// than `ownerRoleID`, that a rule for `membership.*` requires.
    var moderators: [IdentityPublicKeyDescriptor] {
        var admitting = Set(rules.filter { rule in
            rule.actionClasses.contains { $0.hasPrefix(Self.membershipActionPrefix) }
        }.flatMap { $0.anyOf.flatMap { $0.requirements.map(\.role) } })
        admitting.remove(ownerRoleID)
        return members.filter { $0.roles.contains(where: admitting.contains) }.map(\.identity)
    }
}
