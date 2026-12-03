// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
@testable import CellBase

// purpose://candidate.informasjonssystemer-gruppeentitet.quorum-per-access
// PDD informasjonssystemer-gruppeentitet, iterasjon 6, I6-2:
// test.ge.quorum-per-access (Swift column), test.ge.ownership-templates with
// template ids that mean nothing, and the regression that an owner change
// keeps a group's moderators.
//
// A signing requirement is "action class X needs N people with role R". Rule
// and template ids mean nothing: they only point at a rule or record which
// template built a policy. A surface says the requirement from the action
// class and the roles, every rule covering the class, either one enough.
//
//   ids that mean nothing                       testTemplateAndRuleIDsMeanNothing
//   duplicate rule id refused                   testADuplicateRuleIDIsRefused
//   random ids: same verdicts, same texts       testRandomRuleAndTemplateIDsChangeNoVerdictAndNoText
//   membership.admit shows the moderator clause testTheMembershipRequirementShowsTheModeratorClause
//   two covering rules are both shown           testAnActionCoveredByTwoRulesShowsBoth
//   amendment under amendmentRuleID only        testAnAmendmentIsDecidedUnderTheAmendmentRuleOnly
//   owner change keeps moderators (regression)  testAnOwnerChangeKeepsTheModeratorsAndTheMembershipRule
final class GroupQuorumPerAccessTests: GroupEntityPureTestCase {
    private var owners: [Identity] = []
    private var moderator: Identity!
    private var custodianIdentity: Identity!
    private let anchorID = "entity:quorum-group"
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private let since = "2026-10-01T00:00:00Z"

    override func setUp() async throws {
        try await super.setUp()
        owners = [try await identity("o1"), try await identity("o2"), try await identity("o3")]
        moderator = try await identity("moderator")
        custodianIdentity = try await identity("org-vault")
    }

    // MARK: Ids

    func testTemplateAndRuleIDsMeanNothing() throws {
        let ruleIDs = [OwnershipAgreement.rolesRuleID, OwnershipAgreement.governanceRuleID,
                       OwnershipAgreement.membershipRuleID, GovernancePolicy.soleProprietorshipRuleID]
        let templateIDs = OwnershipAgreement.templates.map(\.templateID)
        for id in ruleIDs + templateIDs {
            XCTAssertTrue(GroupIdentifier.isValid(id), id)
        }
        XCTAssertEqual(Set(ruleIDs + templateIDs).count, ruleIDs.count + templateIDs.count)
        // A template's label is found by its id, and the old words find nothing.
        let names = templateIDs.map { GroupLabels.shipped.templateName($0, locale: "en-US") }
        XCTAssertTrue(names.allSatisfy { $0.gap == nil })
        XCTAssertEqual(Set(names.map(\.text)).count, templateIDs.count)
        for word in ["roles-one-governance-all", "all-two", "one-alone", "two-of-three"] {
            XCTAssertNotNil(GroupLabels.shipped.templateName(word, locale: "en-US").gap, word)
            XCTAssertFalse(OwnershipAgreement.templates.contains { $0.templateID == word }, word)
        }
        // Every rule a template builds, and the sole proprietorship rule, is valid.
        let policy = try moderated(.rolesOneGovernanceAll, ownerCount: 2)
        XCTAssertEqual(policy.rules.map(\.ruleID),
                       [OwnershipAgreement.rolesRuleID, OwnershipAgreement.governanceRuleID, OwnershipAgreement.membershipRuleID])
        XCTAssertEqual(policy.amendmentRuleID, OwnershipAgreement.governanceRuleID)
        XCTAssertNoThrow(try GovernancePolicy.soleProprietorship(
            policyID: anchorID, owner: try descriptor(owners[0]), ownerRoleID: TestRole.owner, validFrom: since))
    }

    func testADuplicateRuleIDIsRefused() async throws {
        let base = try moderated(.rolesOneGovernanceAll, ownerCount: 2)
        func verdict(_ change: (inout GovernancePolicy) -> Void) -> GovernancePolicyValidationError? {
            var policy = base
            change(&policy)
            do { try policy.validate(); return nil } catch { return error as? GovernancePolicyValidationError }
        }
        XCTAssertNil(verdict { _ in })
        XCTAssertEqual(verdict { $0.rules[2].ruleID = $0.rules[0].ruleID }, .duplicateRuleID(OwnershipAgreement.rolesRuleID))
        // The amendment rule repeated: "which one" has no answer.
        XCTAssertEqual(verdict { $0.rules[0].ruleID = $0.amendmentRuleID }, .duplicateRuleID(OwnershipAgreement.governanceRuleID))
        XCTAssertEqual(verdict { $0.rules[0].ruleID = "roles" }, .invalidRuleID("roles"))
        XCTAssertEqual(verdict { $0.rules[0].ruleID = " zjvs21ajbrx" }, .invalidRuleID(" zjvs21ajbrx"))
        XCTAssertEqual(verdict { $0.rules[0].ruleID = "ZJVS21AJBRX8" }, .invalidRuleID("ZJVS21AJBRX8"))
        XCTAssertEqual(GovernancePolicyValidationError.duplicateRuleID("x").reasonCode, "duplicate_rule_id")
        XCTAssertEqual(GovernancePolicyValidationError.invalidRuleID("x").reasonCode, "invalid_rule_id")

        // An amendment to a policy with a duplicate rule id is refused.
        let v1 = try moderated(.rolesOneGovernanceAll, ownerCount: 1)
        var v2 = try moderated(.rolesOneGovernanceAll, ownerCount: 2, version: 2, previous: v1)
        v2.rules[2].ruleID = v2.rules[0].ruleID
        let org = try await makeVault(v1, founders: [owners[0]])
        let proposal = try await org.proposeAmendment(next: v2, proposer: try descriptor(owners[0]), now: t0)
        do {
            try await org.amend(to: v2, bundle: try await approve(proposal, by: [owners[0]]), now: t0)
            XCTFail("a policy with a duplicate rule id was adopted")
        } catch {
            XCTAssertEqual(error as? OrganizationVaultError,
                           .amendment(.invalidPolicy(.duplicateRuleID(OwnershipAgreement.rolesRuleID))))
        }
    }

    // MARK: Random ids

    func testRandomRuleAndTemplateIDsChangeNoVerdictAndNoText() async throws {
        let norwegian = try XCTUnwrap(try? GroupMessageTable(validating: [
            "requires.one": "én eier", "requires.two": "to eiere", "requires.all": "alle eiere",
            "requires.moderator-one": "én moderator", "requires.either": "{first}, eller {second}",
        ]))
        for template in OwnershipAgreement.templates {
            let policy = try moderated(template, ownerCount: 3)
            let fixed = try await outcomes(policy, templates: OwnershipAgreement.templates, messages: [.neutralEnglish, norwegian])
            for _ in 0..<3 {
                var renamedRules: [String: String] = [:]
                var renamed = policy
                for index in renamed.rules.indices {
                    let id = GroupIdentifier.random()
                    renamedRules[renamed.rules[index].ruleID] = id
                    renamed.rules[index].ruleID = id
                }
                renamed.amendmentRuleID = try XCTUnwrap(renamedRules[policy.amendmentRuleID])
                let templateID = GroupIdentifier.random()
                for index in renamed.evidence.indices where renamed.evidence[index].kind == OwnershipAgreement.evidenceKind {
                    renamed.evidence[index].reference = templateID
                }
                XCTAssertNoThrow(try renamed.validate())
                let templates = OwnershipAgreement.templates.map {
                    $0.templateID == template.templateID
                        ? OwnershipAgreement(templateID: templateID, roles: $0.roles, governance: $0.governance) : $0
                }
                let random = try await outcomes(renamed, templates: templates, messages: [.neutralEnglish, norwegian])
                XCTAssertEqual(random, fixed, template.templateID)
            }
        }
    }

    // MARK: Requirement texts

    func testTheMembershipRequirementShowsTheModeratorClause() throws {
        let neutral = GroupMessageTable.neutralEnglish
        let start = try moderated(.rolesOneGovernanceAll, ownerCount: 2)
        let admit = GroupEntityCell.requirementText(for: OrganizationActionClass.membershipAdmit, in: start, neutral)
        XCTAssertEqual(admit.text, "one moderator, or one owner")
        XCTAssertEqual(admit.code, .requiresEither)
        // Not the governance quorum, which is all owners.
        XCTAssertEqual(GroupEntityCell.requirementText(for: OrganizationActionClass.policyAmend, in: start, neutral).text,
                       "all owners")
        XCTAssertEqual(GroupEntityCell.requirementText(for: OrganizationActionClass.roleIssue, in: start, neutral).text,
                       "one owner")
        XCTAssertEqual(GroupEntityCell.requirementText(for: OrganizationActionClass.membershipRevoke, in: start, neutral).text,
                       "one moderator, or one owner")
        // The owners' share follows the template's quorum for giving roles.
        let allTwo = try moderated(.allTwo, ownerCount: 2)
        XCTAssertEqual(GroupEntityCell.requirementText(for: OrganizationActionClass.membershipAdmit, in: allTwo, neutral).text,
                       "one moderator, or two owners")

        let norwegian = try GroupMessageTable(validating: [
            "requires.one": "én eier", "requires.moderator-one": "én moderator", "requires.either": "{first}, eller {second}",
        ])
        XCTAssertEqual(GroupEntityCell.requirementText(for: OrganizationActionClass.membershipAdmit, in: start, norwegian).text,
                       "én moderator, eller én eier")
        // A policy that admits no members has no requirement for it.
        let closed = try GovernancePolicy.ownerGroup(
            policyID: anchorID, owners: [try descriptor(owners[0])], agreement: .rolesOneGovernanceAll,
            ownerRoleID: TestRole.owner, validFrom: since)
        XCTAssertEqual(GroupEntityCell.requirementText(for: OrganizationActionClass.membershipAdmit, in: closed, neutral).code,
                       .requiresUnknown)
    }

    func testAnActionCoveredByTwoRulesShowsBoth() throws {
        var policy = try moderated(.rolesOneGovernanceAll, ownerCount: 2)
        let extra = SigningRule(
            ruleID: "k3v8x1q6z9wd",
            anyOf: [ApprovalClause(requirements: [RoleCount(role: TestRole.moderator, minimum: 2)])],
            actionClasses: [OrganizationActionClass.roleIssue])
        let wildcard = SigningRule(
            ruleID: "w1l2d3c4a5r6",
            anyOf: [ApprovalClause(requirements: [RoleCount(role: TestRole.owner, minimum: 1),
                                                  RoleCount(role: TestRole.moderator, minimum: 1)])],
            actionClasses: [GovernancePolicyEvaluator.wildcardActionClass])
        policy.rules += [extra, wildcard]
        XCTAssertNoThrow(try policy.validate())
        // The evaluator's filter: the class itself or the wildcard, in policy order.
        XCTAssertEqual(GroupEntityCell.rules(for: OrganizationActionClass.roleIssue, in: policy).map(\.ruleID),
                       [OwnershipAgreement.rolesRuleID, extra.ruleID, wildcard.ruleID])
        XCTAssertEqual(GroupEntityCell.rules(for: "contract.sign", in: policy).map(\.ruleID), [wildcard.ruleID])
        let neutral = GroupMessageTable.neutralEnglish
        let issue = GroupEntityCell.requirementText(for: OrganizationActionClass.roleIssue, in: policy, neutral)
        XCTAssertEqual(issue.text, "one owner, or 2 moderators, or one owner and one moderator")
        XCTAssertEqual(issue.code, .requiresEither)
        // A clause said twice is shown once.
        policy.rules.append(SigningRule(
            ruleID: "d0u6b1e2r7s9",
            anyOf: [ApprovalClause(requirements: [RoleCount(role: TestRole.owner, minimum: 1)])],
            actionClasses: [OrganizationActionClass.roleIssue]))
        XCTAssertEqual(GroupEntityCell.requirementText(for: OrganizationActionClass.roleIssue, in: policy, neutral).text,
                       issue.text)
        // A role that is neither the owner role nor a moderator role is not
        // named until its label is shown.
        let other = SigningRule(
            ruleID: "o7t4h2e9r5x1",
            anyOf: [ApprovalClause(requirements: [RoleCount(role: TestRole.researcher.asRole, minimum: 1)])],
            actionClasses: ["contract.sign"])
        policy.rules.append(other)
        XCTAssertEqual(GroupEntityCell.requirementText(for: "contract.sign", in: policy, neutral).text,
                       "one owner and one moderator, or unknown")
    }

    // MARK: Amendments

    func testAnAmendmentIsDecidedUnderTheAmendmentRuleOnly() async throws {
        // A second rule covers policy.amend with one owner and stands first;
        // the amendment rule wants all owners.
        var v1 = try moderated(.rolesOneGovernanceAll, ownerCount: 2)
        let first = SigningRule(
            ruleID: "k3v8x1q6z9wd",
            anyOf: [ApprovalClause(requirements: [RoleCount(role: TestRole.owner, minimum: 1)])],
            actionClasses: [OrganizationActionClass.policyAmend])
        v1.rules.insert(first, at: 0)
        XCTAssertNoThrow(try v1.validate())
        let v2 = try moderated(.rolesOneGovernanceAll, ownerCount: 3, version: 2, previous: v1)
        let org = try await makeVault(v1, founders: Array(owners.prefix(2)))
        let proposal = try await org.proposeAmendment(next: v2, proposer: try descriptor(owners[0]), now: t0)

        // The evaluator is unchanged: the first rule met is the one it returns.
        let both = try await approve(proposal, by: Array(owners.prefix(2)))
        XCTAssertEqual(try GovernancePolicyEvaluator.evaluate(policy: v1, bundle: both, now: t0).ruleID, first.ruleID)
        // The decision is under the amendment rule.
        XCTAssertEqual(try GovernancePolicyEvaluator.decide(policy: v1, bundle: both, now: t0).ruleID, v1.amendmentRuleID)

        // One owner meets the first rule, never the amendment rule.
        do {
            try await org.amend(to: v2, bundle: try await approve(proposal, by: [owners[0]]), now: t0)
            XCTFail("one owner amended a policy whose amendment rule wants all")
        } catch {
            XCTAssertEqual(error as? OrganizationVaultError,
                           .amendment(.approvalsRefused(.clauseNotSatisfied(ruleID: OwnershipAgreement.governanceRuleID))))
        }
        // Both owners: a valid amendment is adopted although two rules cover policy.amend.
        try await org.amend(to: v2, bundle: both, now: t0)
        let inForce = await org.policy
        XCTAssertEqual(inForce, v2)
        let journal = await org.journal
        XCTAssertEqual(journal.last?.ruleID, OwnershipAgreement.governanceRuleID)
        let verified = try await org.verifyChain()
        XCTAssertEqual(verified, v2)
        // A restored vault reads the same journal the same way.
        let snapshot = await org.snapshot()
        let restored = try await OrganizationVault(
            restoring: snapshot, expectedSealHash: try snapshot.seal.sealHash(), credentialType: "QuorumCredential",
            custodian: SoftwareOrganizationKeyCustodian(identity: custodianIdentity))
        let restoredPolicy = await restored.policy
        XCTAssertEqual(restoredPolicy, v2)
    }

    func testAnOwnerChangeKeepsTheModeratorsAndTheMembershipRule() async throws {
        let v1 = try moderated(.rolesOneGovernanceAll, ownerCount: 1)
        XCTAssertEqual(v1.moderators.map(\.uuid), [try descriptor(moderator).uuid])
        let added = try GroupEntityCell.nextPolicy(
            replacing: v1, hash: try v1.policyHash(), owners: [try descriptor(owners[0]), try descriptor(owners[1])],
            agreement: .rolesOneGovernanceAll, validFrom: "2026-11-01T00:00:00Z")
        XCTAssertEqual(added.owners.count, 2)
        XCTAssertEqual(added.moderators.map(\.uuid), [try descriptor(moderator).uuid])
        XCTAssertEqual(added.memberRoleID, TestRole.member)
        XCTAssertEqual(added.moderatorRoleIDs, [TestRole.moderator])
        XCTAssertTrue(added.coversMembership)
        XCTAssertEqual(added.rule(id: OwnershipAgreement.membershipRuleID)?.actionClasses, OrganizationActionClass.membershipActions)
        // The moderator keeps the start date the policy gave.
        XCTAssertEqual(added.members.first { $0.identity.uuid == (try? self.descriptor(self.moderator).uuid) }?.validFrom, since)
        XCTAssertEqual(added.previousPolicyHash, try v1.policyHash())
        XCTAssertEqual(added.version, 2)

        // Removing an owner and switching template keep them too.
        let switched = try GroupEntityCell.nextPolicy(
            replacing: added, hash: try added.policyHash(), owners: [try descriptor(owners[1])],
            agreement: .oneAlone, validFrom: "2026-11-02T00:00:00Z")
        XCTAssertEqual(switched.moderators.map(\.uuid), [try descriptor(moderator).uuid])
        XCTAssertEqual(switched.memberRoleID, TestRole.member)
        XCTAssertEqual(switched.owners.map(\.uuid), [try descriptor(owners[1]).uuid])

        // The vault adopts the owner change, and the moderator still admits.
        let org = try await makeVault(v1, founders: [owners[0]])
        let proposal = try await org.proposeAmendment(next: added, proposer: try descriptor(owners[0]), now: t0)
        try await org.amend(to: added, bundle: try await approve(proposal, by: [owners[0]]), now: t0)
        let student = try await identity("student")
        let (admission, credential) = try await org.proposeMembership(
            subject: try descriptor(student), admittedVia: .moderator, validUntil: "2027-06-30",
            proposer: try descriptor(moderator), now: t0)
        let bundle = try await approve(admission, by: [moderator], role: TestRole.moderator)
        _ = try await org.admitMember(credential: credential, bundle: bundle, now: t0)

        // A group without members stays without them.
        let closed = try GovernancePolicy.ownerGroup(
            policyID: anchorID, owners: [try descriptor(owners[0])], agreement: .rolesOneGovernanceAll,
            ownerRoleID: TestRole.owner, validFrom: since)
        let next = try GroupEntityCell.nextPolicy(
            replacing: closed, hash: try closed.policyHash(), owners: [try descriptor(owners[0]), try descriptor(owners[1])],
            agreement: .rolesOneGovernanceAll, validFrom: "2026-11-01T00:00:00Z")
        XCTAssertFalse(next.coversMembership)
        XCTAssertNil(next.memberRoleID)
        XCTAssertTrue(next.moderators.isEmpty)
    }

    // MARK: Helpers

    /// Verdicts and texts with rule positions in place of rule ids, so two
    /// policies that differ only in ids compare equal.
    private func outcomes(_ policy: GovernancePolicy, templates: [OwnershipAgreement], messages: [GroupMessageTable]) async throws -> [String] {
        let position = Dictionary(uniqueKeysWithValues: policy.rules.enumerated().map { ($1.ruleID, $0) })
        var out: [String] = []
        let classes = [OrganizationActionClass.roleIssue, OrganizationActionClass.roleRevoke,
                       OrganizationActionClass.policyAmend, OrganizationActionClass.membershipAdmit,
                       OrganizationActionClass.membershipRevoke]
        let approverSets: [[(Identity, OrganizationRole)]] = [
            [(owners[0], TestRole.owner)],
            [(owners[0], TestRole.owner), (owners[1], TestRole.owner)],
            owners.map { ($0, TestRole.owner) },
            [(moderator, TestRole.moderator)],
        ]
        for actionClass in classes {
            let proposal = OrganizationActionProposal(
                organizationAnchorID: anchorID, policyHash: try policy.policyHash(), actionClass: actionClass,
                payloadHash: Data(repeating: 7, count: 32), payloadSummary: "s", audience: anchorID,
                createdAt: IdentityLinkProtocolService.iso8601(t0), expiresAt: IdentityLinkProtocolService.iso8601(t0.addingTimeInterval(600)),
                nonce: Data(repeating: 1, count: 16), proposer: try descriptor(owners[0]))
            for (index, approvers) in approverSets.enumerated() {
                var approvals: [OrganizationApproval] = []
                for (approver, role) in approvers {
                    approvals.append(try await OrganizationApproval.signed(proposal: proposal, approver: approver, role: role, now: t0))
                }
                let bundle = ApprovalBundle(proposal: proposal, approvals: approvals)
                do {
                    let evaluation = try GovernancePolicyEvaluator.decide(policy: policy, bundle: bundle, now: t0)
                    out.append("\(actionClass)/\(index):met:\(position[evaluation.ruleID] ?? -1):\(evaluation.clauseIndex)")
                } catch {
                    out.append("\(actionClass)/\(index):\(String(String(describing: error).prefix { $0 != "(" }))")
                }
            }
            for table in messages {
                let said = GroupEntityCell.requirementText(for: actionClass, in: policy, table, templates: templates)
                out.append("\(actionClass):\(said.code.rawValue):\(said.text):\(GroupLabels.shipped.actionName(actionClass, locale: "en-US").text)")
            }
        }
        return out
    }

    private func moderated(
        _ agreement: OwnershipAgreement, ownerCount: Int, version: Int = 1, previous: GovernancePolicy? = nil
    ) throws -> GovernancePolicy {
        try GovernancePolicy.ownerGroup(
            policyID: anchorID, version: version, previousPolicyHash: try previous?.policyHash(),
            owners: try owners.prefix(ownerCount).map(descriptor), agreement: agreement,
            ownerRoleID: TestRole.owner, moderatorRoleID: TestRole.moderator, memberRoleID: TestRole.member,
            validFrom: since, moderators: [try descriptor(moderator)])
    }

    private func makeVault(_ v1: GovernancePolicy, founders: [Identity]) async throws -> OrganizationVault {
        var seal = OrganizationGenesisSeal(
            anchorID: anchorID, displayName: "Quorum group", initialPolicyHash: try v1.policyHash(),
            custodianKey: try descriptor(custodianIdentity), founders: try founders.map(descriptor),
            sealedAt: IdentityLinkProtocolService.iso8601(t0))
        for founder in founders {
            try await seal.sign(as: founder, now: t0)
        }
        return try await OrganizationVault(
            seal: seal, initialPolicy: v1,
            custodian: SoftwareOrganizationKeyCustodian(identity: custodianIdentity), credentialType: "QuorumCredential")
    }

    private func approve(
        _ proposal: OrganizationActionProposal, by approvers: [Identity], role: OrganizationRole = TestRole.owner
    ) async throws -> ApprovalBundle {
        var approvals: [OrganizationApproval] = []
        let at = ISO8601DateFormatter().date(from: proposal.createdAt) ?? t0
        for approver in approvers {
            approvals.append(try await OrganizationApproval.signed(proposal: proposal, approver: approver, role: role, now: at))
        }
        return ApprovalBundle(proposal: proposal, approvals: approvals)
    }
}

private extension String {
    var asRole: OrganizationRole { OrganizationRole(rawValue: self) }
}
