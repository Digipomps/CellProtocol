// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

public enum GovernanceEvaluationError: Error, Equatable, Sendable {
    case policyHashMismatch
    case proposalNotYetValid
    case proposalExpired
    case malformedTimestamp(String)
    case noRuleCoversAction(String)
    case actionExcluded(ruleID: String)
    case amountExceedsLimit(ruleID: String)
    case approvalForOtherProposal(approver: String)
    case approvalSignatureInvalid(approver: String)
    case approverNotMember(approver: String)
    case approverLacksRole(approver: String, role: String)
    case approverNotValidAt(approver: String)
    case freshAuthRequired(approver: String)
    case rejected(by: String)
    case clauseNotSatisfied(ruleID: String)
    /// The rule gives and takes back only the roles in its scope, and the
    /// action concerns another role or names none.
    case roleOutsideRuleScope(ruleID: String)
}

public struct GovernanceEvaluation: Equatable, Sendable {
    public var ruleID: String
    public var clauseIndex: Int
    /// UUIDs of the members whose approvals satisfied the clause.
    public var approverUUIDs: [String]
}

/// Pure: policy + bundle + clock → the rule and clause that bind the
/// organization, or the first reason they do not. Fails closed. Nonce replay
/// and freshness-evidence verification belong to the vault, not here.
public enum GovernancePolicyEvaluator {
    public static let wildcardActionClass = "*"

    /// Action classes `*` never covers: a rule must name them. They change who
    /// the owners are or who may enter a cell the organization owns, which no
    /// policy written before these classes existed was asked to allow.
    public static let explicitOnlyActionClasses = OrganizationActionClass.ownerActions + OrganizationActionClass.cellActions
    /// The same for any class added later under these two names.
    static let explicitOnlyPrefixes = ["owner.", "cell."]

    public static func evaluate(
        policy: GovernancePolicy,
        bundle: ApprovalBundle,
        now: Date = Date()
    ) throws -> GovernanceEvaluation {
        let proposal = bundle.proposal
        guard try policy.policyHash() == proposal.policyHash else {
            throw GovernanceEvaluationError.policyHashMismatch
        }
        guard try date(proposal.createdAt) <= now else {
            throw GovernanceEvaluationError.proposalNotYetValid
        }
        guard now <= (try date(proposal.expiresAt)) else {
            throw GovernanceEvaluationError.proposalExpired
        }

        let proposalHash = try proposal.proposalHash()
        var validApprovals: [(member: OrganizationMember, approval: OrganizationApproval)] = []
        for approval in bundle.approvals {
            let who = approval.approver.uuid
            guard approval.proposalHash == proposalHash else {
                throw GovernanceEvaluationError.approvalForOtherProposal(approver: who)
            }
            guard approval.signatureIsValid() else {
                throw GovernanceEvaluationError.approvalSignatureInvalid(approver: who)
            }
            guard let member = policy.members.first(where: { $0.identity == approval.approver }) else {
                throw GovernanceEvaluationError.approverNotMember(approver: who)
            }
            guard member.roles.contains(approval.role) else {
                throw GovernanceEvaluationError.approverLacksRole(approver: who, role: approval.role.rawValue)
            }
            let approvedAt = try date(approval.approvedAt)
            guard try date(member.validFrom) <= approvedAt,
                  try member.validUntil.map({ approvedAt <= (try date($0)) }) ?? true else {
                throw GovernanceEvaluationError.approverNotValidAt(approver: who)
            }
            if approval.decision == .reject {
                throw GovernanceEvaluationError.rejected(by: who)
            }
            validApprovals.append((member, approval))
        }

        let wildcardCovers = explicitOnlyActionClasses.contains(proposal.actionClass) == false
            && explicitOnlyPrefixes.contains(where: { proposal.actionClass.hasPrefix($0) }) == false
        let candidates = policy.rules.filter { rule in
            rule.actionClasses.contains(proposal.actionClass)
                || (wildcardCovers && rule.actionClasses.contains(wildcardActionClass))
        }
        guard candidates.isEmpty == false else {
            throw GovernanceEvaluationError.noRuleCoversAction(proposal.actionClass)
        }

        // Report the most precise reason: a rule whose approvers suffice but
        // whose exclusion, limit or fresh-auth gate blocks the action beats a
        // rule the approvers never met.
        var firstGateFailure: GovernanceEvaluationError?
        var firstFailure: GovernanceEvaluationError?
        for rule in candidates {
            do {
                return try evaluate(rule: rule, proposal: proposal, approvals: validApprovals, policy: policy, now: now)
            } catch let error as GovernanceEvaluationError {
                if case .clauseNotSatisfied = error {} else if firstGateFailure == nil { firstGateFailure = error }
                if firstFailure == nil { firstFailure = error }
            }
        }
        throw firstGateFailure ?? firstFailure ?? GovernanceEvaluationError.noRuleCoversAction(proposal.actionClass)
    }

    private static func evaluate(
        rule: SigningRule,
        proposal: OrganizationActionProposal,
        approvals: [(member: OrganizationMember, approval: OrganizationApproval)],
        policy: GovernancePolicy,
        now: Date
    ) throws -> GovernanceEvaluation {
        // One vote per person per role. A person approving twice counts once.
        var rolesByPerson: [String: Set<OrganizationRole>] = [:]
        for entry in approvals {
            rolesByPerson[entry.member.identity.uuid, default: []].insert(entry.approval.role)
        }

        var match: (index: Int, people: Set<String>)?
        for (index, clause) in rule.anyOf.enumerated() {
            if let people = try satisfiers(of: clause, rolesByPerson: rolesByPerson, policy: policy, now: now) {
                match = (index, people)
                break
            }
        }
        guard let match else {
            throw GovernanceEvaluationError.clauseNotSatisfied(ruleID: rule.ruleID)
        }

        guard rule.excludedActions.contains(proposal.actionClass) == false else {
            throw GovernanceEvaluationError.actionExcluded(ruleID: rule.ruleID)
        }
        if let scope = rule.roleScope, roleScopedActionClasses.contains(proposal.actionClass) {
            // Fails closed: a scoped rule never covers a proposal that does not
            // name its roles. That they are the payload's roles is the vault's check.
            let subjectRoles = proposal.subjectRoles ?? []
            guard subjectRoles.isEmpty == false, subjectRoles.allSatisfy(scope.contains) else {
                throw GovernanceEvaluationError.roleOutsideRuleScope(ruleID: rule.ruleID)
            }
        }
        if let max = rule.limits?.maxAmount {
            // A rule with a limit never covers an action without a stated amount.
            guard let amount = proposal.amount,
                  amount.currency == max.currency,
                  amount.minorUnits <= max.minorUnits else {
                throw GovernanceEvaluationError.amountExceedsLimit(ruleID: rule.ruleID)
            }
        }
        if rule.requiresFreshAuth {
            for entry in approvals where entry.approval.freshAuthEvidence == nil {
                throw GovernanceEvaluationError.freshAuthRequired(approver: entry.approval.approver.uuid)
            }
        }
        return GovernanceEvaluation(ruleID: rule.ruleID, clauseIndex: match.index, approverUUIDs: match.people.sorted())
    }

    /// The action classes a rule's `roleScope` restricts.
    static let roleScopedActionClasses = ["role.issue", "role.revoke"]

    /// Returns the people used, or nil if the clause cannot be met.
    private static func satisfiers(
        of clause: ApprovalClause,
        rolesByPerson: [String: Set<OrganizationRole>],
        policy: GovernancePolicy,
        now: Date
    ) throws -> Set<String>? {
        guard clause.requirements.allSatisfy({ $0.minimum >= 1 }) else { return nil }
        // "Every holder" is counted among distinct people, whatever the clause says.
        let distinct = clause.distinctPersons || clause.requirements.contains { $0.everyHolder == true }
        // Expand "role × count" into slots and fill them with distinct people
        // by backtracking; policies are small, so this is cheap.
        // An "every holder" slot is filled only by someone who holds the role
        // now: an approval from a member whose time ran out does not stand in
        // for one who still holds it.
        var slots: [(role: OrganizationRole, among: Set<String>?)] = []
        for requirement in clause.requirements {
            var count = requirement.minimum
            var among: Set<String>?
            if requirement.everyHolder == true {
                let current = try holders(of: requirement.role, in: policy, at: now)
                count = max(count, current.count)
                among = current
            }
            for _ in 0..<count { slots.append((requirement.role, among)) }
        }
        var used = Set<String>()
        func fill(_ index: Int) -> Bool {
            if index == slots.count { return true }
            for (person, roles) in rolesByPerson.sorted(by: { $0.key < $1.key }) where roles.contains(slots[index].role) {
                if let among = slots[index].among, among.contains(person) == false { continue }
                if distinct, used.contains(person) { continue }
                let inserted = used.insert(person).inserted
                if fill(index + 1) { return true }
                if inserted { used.remove(person) }
            }
            return false
        }
        return fill(0) ? used : nil
    }

    /// The members who hold `role` and whose time has not run out at `now`,
    /// by uuid. A member whose time has not begun counts: the clock here is
    /// the approvers' own when a chain is verified, and an earlier time must
    /// not make "every holder" fewer.
    private static func holders(of role: OrganizationRole, in policy: GovernancePolicy, at now: Date) throws -> Set<String> {
        var current = Set<String>()
        for member in policy.members where member.roles.contains(role) {
            guard try member.validUntil.map({ now <= (try date($0)) }) ?? true else { continue }
            current.insert(member.identity.uuid)
        }
        return current
    }

    private static func date(_ text: String) throws -> Date {
        guard let date = ISO8601DateFormatter().date(from: text) else {
            throw GovernanceEvaluationError.malformedTimestamp(text)
        }
        return date
    }
}
