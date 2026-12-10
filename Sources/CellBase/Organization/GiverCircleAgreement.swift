// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

// purpose://candidate.gruppeeid-celle.informal-group
// purpose://candidate.gruppeeid-celle.founded-without-founder-ownership
//
// A giver circle is an informal group: the people who give to one wish list.
// It is founded by the owner of the list, who is not one of the givers and
// holds only the role inviter. Every giver is an owner of the circle.
//
// The rules, as data (PDD_gruppeeid-celle_2026-11-18, contract
// giverkrets_regelmal_v0.json, as changed 2026-12-10):
//   slipp-inn  the inviter alone, or two givers together, let a giver in: make
//              her an owner, give the role «giver», and have the vault sign
//              access to a cell the circle owns.
//   ta-ut      two givers together take a giver out, take the role back and
//              revoke access to the cell. The inviter is not counted.
//   meld-ut    a giver leaves on their own.
//   regler     every giver, and never fewer than two, changes the rules.
//              The inviter is not counted.
//
// Only a giver can be let into the circle's cell (cellAccessRole). A giver who
// is taken out keeps the access already signed until it is revoked
// (cell.remove) or runs out; taking a giver out does not revoke it by itself.
//
// What follows, and is not prevented here: a circle with one giver can take
// nobody out, and a circle with no giver or one giver cannot change its
// rules. The inviter can let in keys of her own. Each then stands in the list
// of givers, with its key, for every giver to see; but one such key can be let
// into the cell, and two of them are "two givers" and can take the others
// out. These rules keep the inviter out only as long as the givers know who
// the givers are. Two givers can likewise shrink the circle until they are
// "every giver". The role «giver» can be given to any key; it opens nothing
// by itself.

public enum GiverCircleAgreement {
    public static let templateID = "giver-circle"
    public static let admissionRuleID = "slipp-inn"
    public static let removalRuleID = "ta-ut"
    public static let leaveRuleID = "meld-ut"
    public static let rulesRuleID = "regler"
    /// The one role credential the admission rule may give and take back.
    public static let giverRole = "giver"

    public static var signingRules: [SigningRule] {
        [
            SigningRule(
                ruleID: admissionRuleID,
                anyOf: [
                    ApprovalClause(requirements: [RoleCount(role: .inviter, minimum: 1)]),
                    ApprovalClause(requirements: [RoleCount(role: .owner, minimum: 2)]),
                ],
                actionClasses: [
                    OrganizationActionClass.roleIssue, OrganizationActionClass.ownerAdd, OrganizationActionClass.cellAdmit,
                ],
                roleScope: [giverRole]
            ),
            SigningRule(
                ruleID: removalRuleID,
                anyOf: [ApprovalClause(requirements: [RoleCount(role: .owner, minimum: 2)])],
                actionClasses: [
                    OrganizationActionClass.roleRevoke, OrganizationActionClass.ownerRemove, OrganizationActionClass.cellRemove,
                ],
                roleScope: [giverRole]
            ),
            SigningRule(
                ruleID: leaveRuleID,
                anyOf: [ApprovalClause(requirements: [RoleCount(role: .owner, minimum: 1)])],
                actionClasses: [OrganizationActionClass.ownerLeave]
            ),
            SigningRule(
                ruleID: rulesRuleID,
                anyOf: [ApprovalClause(requirements: [RoleCount(role: .owner, minimum: 2, everyHolder: true)])],
                actionClasses: [OrganizationActionClass.policyAmend]
            ),
        ]
    }
}

public extension GovernancePolicy {
    /// Policy v1 of a giver circle: the inviter and no owners. Givers come in
    /// afterwards as owner changes. Seal it with `founderRole: .inviter`.
    static func giverCircle(
        policyID: String,
        inviter: IdentityPublicKeyDescriptor,
        validFrom: String
    ) -> GovernancePolicy {
        GovernancePolicy(
            policyID: policyID,
            version: 1,
            members: [OrganizationMember(identity: inviter, roles: [.inviter], validFrom: validFrom)],
            rules: GiverCircleAgreement.signingRules,
            amendmentRuleID: GiverCircleAgreement.rulesRuleID,
            evidence: [PolicyEvidenceReference(kind: OwnershipAgreement.evidenceKind, reference: GiverCircleAgreement.templateID)],
            validFrom: validFrom,
            cellAccessRole: .owner
        )
    }
}
