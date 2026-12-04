// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

// purpose://candidate.informasjonssystemer-gruppeentitet.access-in-agreement
//
// Who may act on a group's proposals, read from the policy in force and
// nothing else. A role grants nothing by its name: a member may propose or
// decide an action when they hold a role a clause of a rule that decides
// the action requires. The same filter the evaluator uses decides which
// rules those are, so a cell never lets in someone the vault would not
// count.
//
// Two layers stay apart. The Agreement condition of a cell decides who may
// reach the cell's keys; the signing rule in the vault decides whether the
// group acts. These functions are what the conditions of the group's cells
// read; the vault decides again on its own.

extension GovernancePolicy {
    /// The rules that decide `actionClass`: the amendment rule alone for
    /// `policy.amend` (as `GovernancePolicyEvaluator.decide` does), and every
    /// rule that covers the class otherwise.
    public func decidingRules(for actionClass: String) -> [SigningRule] {
        if actionClass == OrganizationActionClass.policyAmend {
            return rules.filter { $0.ruleID == amendmentRuleID }
        }
        return rules(covering: actionClass)
    }

    /// The roles a clause of a rule deciding `actionClass` requires.
    public func decidingRoles(for actionClass: String) -> Set<OrganizationRole> {
        Set(decidingRules(for: actionClass).flatMap { $0.anyOf.flatMap { $0.requirements.map(\.role) } })
    }

    /// The member whose key `presented` has, when that member holds a role
    /// a rule deciding `actionClass` requires. Matched on uuid, key,
    /// algorithm and curve; a display name matches nothing.
    public func member(
        _ presented: IdentityPublicKeyDescriptor, actingOn actionClass: String
    ) -> OrganizationMember? {
        let roles = decidingRoles(for: actionClass)
        guard roles.isEmpty == false else { return nil }
        return members.first {
            GroupKeyMaterial.same($0.identity, presented) && $0.roles.contains(where: roles.contains)
        }
    }

    /// The action classes the membership cell's template reaches, and only
    /// these.
    public static let membershipCellActionClasses: [String] = OrganizationActionClass.membershipActions

    /// The roles a rule that names `membership.admit` or `membership.revoke`
    /// requires. A wildcard rule names neither: it admits no member
    /// (`coversMembership`), so it lets nobody into the membership cell.
    public var membershipCellRoles: Set<OrganizationRole> {
        let named = Set(Self.membershipCellActionClasses)
        return Set(rules.filter { rule in rule.actionClasses.contains(where: named.contains) }
            .flatMap { $0.anyOf.flatMap { $0.requirements.map(\.role) } })
    }

    /// The membership cell's condition: the member whose key `presented`
    /// has, holding a role a rule for `membership.*` names, in a policy that
    /// names its member role. nil for everyone else.
    public func membershipCellMember(_ presented: IdentityPublicKeyDescriptor) -> OrganizationMember? {
        guard memberRoleID != nil else { return nil }
        let roles = membershipCellRoles
        guard roles.isEmpty == false else { return nil }
        return members.first {
            GroupKeyMaterial.same($0.identity, presented) && $0.roles.contains(where: roles.contains)
        }
    }
}
