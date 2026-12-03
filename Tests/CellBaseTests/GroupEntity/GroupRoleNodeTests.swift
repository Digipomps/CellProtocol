// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
@testable import CellBase

// purpose://candidate.informasjonssystemer-gruppeentitet.role-node
// PDD informasjonssystemer-gruppeentitet, iterasjon 6, I6-1: test.ge.role-node
// (Swift column), test.ge.owners-rules, and the medlemsbevis PDD's
// test.mod.scope-negative.
//
// A role is a node: an id that means nothing, a label for recognising it,
// and the relations it stands in. No code knows a role by its word; the
// policy says which role owns the group (`ownerRoleID`) and which role a
// membership credential carries (`memberRoleID`).
//
//   id format, no trimming                    testARoleIDIsTwelveCharactersOfLowerCaseASCII
//   policy validation (I6-1 point 2)          testThePolicySaysWhoOwnsAndWhoIsAMember
//   genesis and amendment validate            testGenesisAndAmendmentRefuseAPolicyThatDoesNotSayWhoOwns
//   owner follows ownerRoleID                 testOwnersAreTheHoldersOfTheOwnerRoleWhateverTheAmendmentRule
//   a label changes no verdict and no hash    testALabelChangesNoVerdictAndNoHash
//   random ids, same verdicts                 testRandomRoleIDsGiveTheSameVerdicts
//   owners-rules with role ids that mean nothing  testOwnersRulesHoldWithRoleIDsThatMeanNothing
//   scope-negative                            testAModeratorSignsOnlyTheMemberRole
//   no role word in CellBase                  testNoRoleIsKnownByItsWordInCellBase
final class GroupRoleNodeTests: GroupEntityPureTestCase {
    private var kjetil: Identity!
    private var petter: Identity!
    private var moderator: Identity!
    private var student: Identity!
    private var custodianIdentity: Identity!
    private let anchorID = "entity:role-node-group"
    private let credentialType = "RoleNodeCredential"
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() async throws {
        try await super.setUp()
        kjetil = try await identity("kjetil")
        petter = try await identity("petter")
        moderator = try await identity("moderator")
        student = try await identity("student")
        custodianIdentity = try await identity("org-vault")
    }

    // MARK: Id format

    func testARoleIDIsTwelveCharactersOfLowerCaseASCII() {
        XCTAssertEqual(GroupIdentifier.length, 12)
        for valid in ["q7f2k9m4x1ta", "abcdefghijkl", "000000000000", "------------", "a-b-c-d-e-f-"] {
            XCTAssertTrue(GroupIdentifier.isValid(valid), valid)
        }
        for invalid in [
            "", "owner", "moderator", "member", "student", "Student",
            "q7f2k9m4x1t", "q7f2k9m4x1taa", "Q7F2K9M4X1TA", "q7f2k9m4x1t_",
            " q7f2k9m4x1ta", "q7f2k9m4x1ta ", "q7f2k9m4x1ta\n", "q7f2k9 m4x1t",
            "q7f2k9m4x1t\u{00E5}", "q7f2k9m4x1\u{00E5}", "q7f2k9m4x1t\u{0430}", "q7f2k9m4x1t\u{200D}",
            "q7f2k9m4x1\u{FF54}a",
        ] {
            XCTAssertFalse(GroupIdentifier.isValid(invalid), invalid.debugDescription)
        }
        let made = (0..<64).map { _ in GroupIdentifier.random() }
        XCTAssertTrue(made.allSatisfy(GroupIdentifier.isValid))
        XCTAssertEqual(Set(made).count, made.count, "64 fresh ids collided")
    }

    // MARK: Policy validation (I6-1 point 2)

    func testThePolicySaysWhoOwnsAndWhoIsAMember() throws {
        // An owner set-up without moderators and without a member role.
        let sole = try GovernancePolicy.soleProprietorship(
            policyID: anchorID, owner: try d(kjetil), ownerRoleID: TestRole.owner, validFrom: iso(t0))
        XCTAssertNil(sole.memberRoleID)
        XCTAssertNoThrow(try sole.validate())
        XCTAssertFalse(sole.coversMembership, "a wildcard rule admits no member")
        let plain = try ownerGroup(admitsMembers: false)
        XCTAssertNil(plain.memberRoleID)
        XCTAssertNoThrow(try plain.validate())

        let moderated = try ownerGroup(admitsMembers: true)
        XCTAssertEqual(moderated.ownerRoleID, TestRole.owner)
        XCTAssertEqual(moderated.memberRoleID, TestRole.member)
        XCTAssertNoThrow(try moderated.validate())

        func verdict(_ change: (inout GovernancePolicy) -> Void) -> GovernancePolicyValidationError? {
            var policy = moderated
            change(&policy)
            do {
                try policy.validate()
                return nil
            } catch {
                return error as? GovernancePolicyValidationError
            }
        }
        XCTAssertEqual(verdict { $0.memberRoleID = $0.ownerRoleID }, .memberRoleIsOwnerRole)
        XCTAssertEqual(verdict { $0.memberRoleID = TestRole.moderator }, .memberRoleApproves)
        XCTAssertEqual(verdict { $0.ownerRoleID = OrganizationRole(rawValue: "x9k2m4p6r8tq") }, .ownerRoleNotHeld)
        XCTAssertEqual(verdict { policy in
            let governance = policy.rules.firstIndex { $0.ruleID == policy.amendmentRuleID }!
            policy.rules[governance].anyOf = [ApprovalClause(requirements: [RoleCount(role: TestRole.moderator, minimum: 1)])]
        }, .ownerRoleNotRequiredByAmendmentRule)
        XCTAssertEqual(verdict { $0.memberRoleID = nil }, .memberRoleMissing)
        XCTAssertEqual(verdict { $0.amendmentRuleID = "nowhere" }, .amendmentRuleMissing)
        XCTAssertEqual(verdict { $0.ownerRoleID = OrganizationRole(rawValue: "owner") }, .invalidRoleID("owner"))
        XCTAssertEqual(verdict { $0.memberRoleID = OrganizationRole(rawValue: "member") }, .invalidRoleID("member"))
        XCTAssertEqual(verdict { $0.members[0].roles.append(OrganizationRole(rawValue: "r\u{00F8}lle-abcdef")) },
                       .invalidRoleID("r\u{00F8}lle-abcdef"))
        XCTAssertEqual(verdict { $0.rules[0].anyOf[0].requirements[0].role = OrganizationRole(rawValue: "Owner") },
                       .invalidRoleID("Owner"))
        // Without a membership rule the member role is optional; when it is
        // there, the same rules hold.
        var plainWithMember = plain
        plainWithMember.memberRoleID = TestRole.member
        XCTAssertNoThrow(try plainWithMember.validate())
        plainWithMember.memberRoleID = TestRole.owner
        XCTAssertThrowsError(try plainWithMember.validate()) {
            XCTAssertEqual($0 as? GovernancePolicyValidationError, .memberRoleIsOwnerRole)
        }

        // The builders refuse what they cannot state.
        XCTAssertThrowsError(try GovernancePolicy.ownerGroup(
            policyID: anchorID, owners: [try d(kjetil)], agreement: .rolesOneGovernanceAll,
            ownerRoleID: TestRole.owner, validFrom: iso(t0), moderators: [try d(moderator)])) {
            XCTAssertEqual($0 as? OwnershipAgreementError, .membershipRolesMissing)
        }
        XCTAssertThrowsError(try GovernancePolicy.ownerGroup(
            policyID: anchorID, owners: [try d(kjetil)], agreement: .rolesOneGovernanceAll,
            ownerRoleID: TestRole.owner, moderatorRoleID: TestRole.owner, memberRoleID: TestRole.member,
            validFrom: iso(t0), admitsMembers: true)) {
            XCTAssertEqual($0 as? OwnershipAgreementError, .moderatorRoleIsOwnerRole)
        }
        XCTAssertThrowsError(try GovernancePolicy.ownerGroup(
            policyID: anchorID, owners: [try d(kjetil)], agreement: .rolesOneGovernanceAll,
            ownerRoleID: TestRole.owner, moderatorRoleID: TestRole.moderator, memberRoleID: TestRole.moderator,
            validFrom: iso(t0), admitsMembers: true)) {
            XCTAssertEqual($0 as? OwnershipAgreementError, .invalidPolicy(.memberRoleApproves))
        }
        XCTAssertThrowsError(try GovernancePolicy.ownerGroup(
            policyID: anchorID, owners: [try d(kjetil)], agreement: .rolesOneGovernanceAll,
            ownerRoleID: OrganizationRole(rawValue: "owner"), validFrom: iso(t0))) {
            XCTAssertEqual($0 as? OwnershipAgreementError, .invalidPolicy(.invalidRoleID("owner")))
        }
        XCTAssertThrowsError(try GovernancePolicy.soleProprietorship(
            policyID: anchorID, owner: try d(kjetil), ownerRoleID: OrganizationRole(rawValue: "owner"), validFrom: iso(t0)))
    }

    func testGenesisAndAmendmentRefuseAPolicyThatDoesNotSayWhoOwns() async throws {
        // Genesis: a policy whose owner role nobody holds is refused even
        // when every founder signed it.
        var orphan = try ownerGroup(admitsMembers: false)
        orphan.ownerRoleID = OrganizationRole(rawValue: "x9k2m4p6r8tq")
        orphan.rules = orphan.rules.map { rule in
            var rule = rule
            rule.anyOf = rule.anyOf.map { ApprovalClause(requirements: $0.requirements.map {
                RoleCount(role: OrganizationRole(rawValue: "x9k2m4p6r8tq"), minimum: $0.minimum)
            }, distinctPersons: $0.distinctPersons) }
            return rule
        }
        var seal = OrganizationGenesisSeal(
            anchorID: anchorID, displayName: "Role node group", initialPolicyHash: try orphan.policyHash(),
            custodianKey: try d(custodianIdentity), founders: [try d(kjetil)], sealedAt: iso(t0))
        try await seal.sign(as: kjetil, now: t0)
        XCTAssertThrowsError(try seal.verify(initialPolicy: orphan)) {
            XCTAssertEqual($0 as? OrganizationGenesisError, .invalidPolicy(.ownerRoleNotHeld))
        }

        // Amendment: approved under the rule in force, still refused when
        // the next policy names no member role for its membership rule.
        let org = try await makeVault()
        let current = await org.policy
        var next = try ownerGroup(admitsMembers: true, version: 2, previous: try current.policyHash())
        next.memberRoleID = nil
        let amendment = try await org.proposeAmendment(next: next, proposer: try d(kjetil), now: t0)
        await assertVault(.amendment(.invalidPolicy(.memberRoleMissing))) {
            try await org.amend(to: next, bundle: try await self.approve(amendment, by: [(self.kjetil, TestRole.owner)]), now: self.t0)
        }
    }

    // MARK: Owner follows ownerRoleID

    func testOwnersAreTheHoldersOfTheOwnerRoleWhateverTheAmendmentRule() throws {
        // A policy whose amendment rule is the membership rule: a moderator
        // alone may amend. The moderator is still no owner, so the group
        // cell still lets in the owners only.
        var policy = try ownerGroup(admitsMembers: true)
        policy.amendmentRuleID = OwnershipAgreement.membershipRuleID
        XCTAssertNoThrow(try policy.validate())
        XCTAssertEqual(policy.owners.map(\.uuid), [try d(kjetil).uuid])
        XCTAssertEqual(policy.moderators.map(\.uuid), [try d(moderator).uuid])

        // The same people under other role ids: owners follow the field,
        // not a word and not a position in a rule.
        let renamed = try ownerGroup(admitsMembers: true, roles: (
            OrganizationRole(rawValue: "a1b2c3d4e5f6"), OrganizationRole(rawValue: "f6e5d4c3b2a1"),
            OrganizationRole(rawValue: "0z9y8x7w6v5u")))
        XCTAssertEqual(renamed.owners.map(\.uuid), [try d(kjetil).uuid])
        XCTAssertEqual(renamed.moderators.map(\.uuid), [try d(moderator).uuid])
        var swapped = renamed
        swapped.ownerRoleID = OrganizationRole(rawValue: "f6e5d4c3b2a1")
        XCTAssertEqual(swapped.owners.map(\.uuid), [try d(moderator).uuid], "owners are whoever holds ownerRoleID")
        XCTAssertThrowsError(try swapped.validate(), "the amendment rule does not require that role")
    }

    // MARK: Labels

    func testALabelChangesNoVerdictAndNoHash() async throws {
        let parties = try await makeParties(founderNames: ["kjetil", "petter"])
        let draft = try makeDraft(parties)
        let labelled = try GroupDefinition(validating: draft)
        var relabelledDraft = draft
        guard case .closed(let roles) = draft.initialRoles else { return XCTFail("closed catalogue expected") }
        relabelledDraft.initialRoles = .closed(roles.map { GroupRole(id: $0.id, labels: $0.labels.mapValues { "Renamed " + $0 }) })
        let relabelled = try GroupDefinition(validating: relabelledDraft)
        XCTAssertNotEqual(labelled, relabelled)
        XCTAssertEqual(try labelled.definitionHash(), try relabelled.definitionHash())
        XCTAssertEqual(try labelled.expectedSealHash(), try relabelled.expectedSealHash())
        XCTAssertEqual(try labelled.initialPolicy().policyHash(), try relabelled.initialPolicy().policyHash())
        for role in roles {
            XCTAssertEqual(labelled.initialRoles.allows(role.id), relabelled.initialRoles.allows(role.id))
            for label in role.labels.values {
                XCTAssertFalse(relabelled.initialRoles.allows(label), "a label is never an id")
            }
        }
        // The condition a consumer writes carries the id only: the same
        // requirement under either label.
        let condition = GroupRoleCondition(
            name: "c", anchor: labelled.anchor, issuerDID: try labelled.issuerDID(), role: TestRole.student,
            credentialKeypath: "identity.claims.role", trustContextID: "c")
        XCTAssertNil(condition.fault)
        XCTAssertEqual(condition.requirement?.role, TestRole.student)
        var labelledRole = condition
        labelledRole.role = "Student"
        XCTAssertEqual(labelledRole.fault, .roleInvalid)
    }

    // MARK: Random ids give the same verdicts

    func testRandomRoleIDsGiveTheSameVerdicts() async throws {
        let fixed = try await verdicts(roles: (TestRole.owner, TestRole.moderator, TestRole.member))
        XCTAssertEqual(fixed, [
            "issue-by-owner:met:\(OwnershipAgreement.rolesRuleID)",
            "issue-by-moderator:refused(CellBase.GovernanceEvaluationError.clauseNotSatisfied(ruleID: \"\(OwnershipAgreement.rolesRuleID)\"))",
            "admit-by-moderator:met:\(OwnershipAgreement.membershipRuleID):member-role",
            "admit-by-owner:met:\(OwnershipAgreement.membershipRuleID):member-role",
            "amend-by-moderator:amendment(CellBase.GovernancePolicyChainError.approvalsRefused(CellBase.GovernanceEvaluationError.clauseNotSatisfied(ruleID: \"\(OwnershipAgreement.governanceRuleID)\")))",
            "admit-other-role:notAMembershipCredential",
            "issue-member-role:membershipNeedsMembershipAdmit",
            "revoke-membership:met:\(OwnershipAgreement.membershipRuleID)",
            "revoke-role-as-membership:notAMembershipCredential",
        ])
        for _ in 0..<3 {
            let random = (OrganizationRole(rawValue: GroupIdentifier.random()),
                          OrganizationRole(rawValue: GroupIdentifier.random()),
                          OrganizationRole(rawValue: GroupIdentifier.random()))
            let again = try await verdicts(roles: random)
            XCTAssertEqual(again, fixed, "\(random)")
        }
    }

    // MARK: test.ge.owners-rules, with role ids that mean nothing

    func testOwnersRulesHoldWithRoleIDsThatMeanNothing() async throws {
        let owner = OrganizationRole(rawValue: GroupIdentifier.random())
        let v1 = try GovernancePolicy.ownerGroup(
            policyID: anchorID, owners: [try d(kjetil), try d(petter)], agreement: .rolesOneGovernanceAll,
            ownerRoleID: owner, validFrom: iso(Date(timeIntervalSince1970: 1_700_000_000)))
        let org = try await makeVault(policy: v1, founders: [kjetil, petter])

        // One owner gives a role.
        let (proposal, credential) = try await org.proposeRole(
            subject: try d(student), role: TestRole.researcher, cohort: nil, validUntil: "2027-06-30",
            proposer: try d(kjetil), now: t0)
        _ = try await org.issueRole(credential: credential, bundle: try await approve(proposal, by: [(kjetil, owner)]), now: t0)

        // One owner alone cannot add a third; both together can, as distinct people.
        let third = try await identity("third")
        let v2 = try GovernancePolicy.ownerGroup(
            policyID: anchorID, version: 2, previousPolicyHash: try v1.policyHash(),
            owners: [try d(kjetil), try d(petter), try d(third)], agreement: .rolesOneGovernanceAll,
            ownerRoleID: owner, validFrom: iso(Date(timeIntervalSince1970: 1_700_000_000)))
        let amendment = try await org.proposeAmendment(next: v2, proposer: try d(kjetil), now: t0)
        await assertVault(.amendment(.approvalsRefused(.clauseNotSatisfied(ruleID: OwnershipAgreement.governanceRuleID)))) {
            try await org.amend(to: v2, bundle: try await self.approve(amendment, by: [(self.kjetil, owner)]), now: self.t0)
        }
        await assertVault(.amendment(.approvalsRefused(.clauseNotSatisfied(ruleID: OwnershipAgreement.governanceRuleID)))) {
            try await org.amend(to: v2, bundle: try await self.approve(amendment, by: [(self.kjetil, owner), (self.kjetil, owner)]), now: self.t0)
        }
        try await org.amend(to: v2, bundle: try await approve(amendment, by: [(kjetil, owner), (petter, owner)]), now: t0)
        let inForce = await org.policy
        XCTAssertEqual(inForce.owners.count, 3)
        XCTAssertEqual(inForce.ownerRoleID, owner)
    }

    // MARK: test.mod.scope-negative

    func testAModeratorSignsOnlyTheMemberRole() async throws {
        let org = try await makeVault()
        // A membership credential is the policy's member role, never another.
        XCTAssertThrowsError(try OrganizationRoleCredential.unsigned(
            organizationAnchorID: anchorID, credentialType: credentialType, custodian: try d(custodianIdentity),
            subject: try d(student), role: TestRole.researcher, cohort: nil, validUntil: "2027-06-30",
            policyHash: Data(), issuedAt: t0, memberRoleID: TestRole.member.rawValue, admittedVia: .moderator))
        XCTAssertThrowsError(try OrganizationRoleCredential.unsigned(
            organizationAnchorID: anchorID, credentialType: credentialType, custodian: try d(custodianIdentity),
            subject: try d(student), role: TestRole.member.rawValue, cohort: nil, validUntil: "2027-06-30",
            policyHash: Data(), issuedAt: t0, memberRoleID: TestRole.member.rawValue))
        // Without a member role nothing carries admittedVia.
        XCTAssertThrowsError(try OrganizationRoleCredential.unsigned(
            organizationAnchorID: anchorID, credentialType: credentialType, custodian: try d(custodianIdentity),
            subject: try d(student), role: TestRole.researcher, cohort: nil, validUntil: "2027-06-30",
            policyHash: Data(), issuedAt: t0, memberRoleID: nil, admittedVia: .moderator))
        do {
            _ = try await org.proposeRole(
                subject: try d(student), role: TestRole.member.rawValue, cohort: nil, validUntil: "2027-06-30",
                proposer: try d(kjetil), now: t0)
            XCTFail("role.issue gave the member role")
        } catch {
            XCTAssertEqual(error as? OrganizationRoleCredential.CredentialError, .admittedViaOnlyOnMembership)
        }

        // A proposal under membership.admit whose credential names another
        // role is refused before any signature, whoever approved it.
        let (proposal, unsigned) = try await org.proposeMembership(
            subject: try d(student), admittedVia: .moderator, validUntil: "2027-06-30",
            proposer: try d(moderator), now: t0)
        var promoted = unsigned
        promoted.credentialSubject[OrganizationRoleCredential.Field.role] = .string(TestRole.researcher)
        await assertVault(.notAMembershipCredential(promoted.id)) {
            try await org.admitMember(credential: promoted, bundle: try await self.approve(proposal, by: [(self.moderator, TestRole.moderator)]), now: self.t0)
        }
        await assertVault(.notAMembershipCredential(promoted.id)) {
            try await org.admitMember(credential: promoted, bundle: try await self.approve(proposal, by: [(self.kjetil, TestRole.owner)]), now: self.t0)
        }
        // role.issue with the member role is refused, with or without admittedVia.
        var bare = unsigned
        bare.credentialSubject[OrganizationRoleCredential.Field.admittedVia] = nil
        await assertVault(.membershipNeedsMembershipAdmit) {
            try await org.issueRole(credential: bare, bundle: try await self.approve(proposal, by: [(self.kjetil, TestRole.owner)]), now: self.t0)
        }
        // And the one the moderator may sign.
        let signed = try await org.admitMember(
            credential: unsigned, bundle: try await approve(proposal, by: [(moderator, TestRole.moderator)]), now: t0)
        XCTAssertEqual(signed.credentialSubject[OrganizationRoleCredential.Field.role], .string(TestRole.member.rawValue))

        // A group without a member role admits nobody.
        let closed = try await makeVault(policy: try ownerGroup(admitsMembers: false), founders: [kjetil])
        do {
            _ = try await closed.proposeMembership(
                subject: try d(student), admittedVia: .moderator, validUntil: "2027-06-30", proposer: try d(kjetil), now: t0)
            XCTFail("a group without a member role proposed a membership")
        } catch {
            XCTAssertEqual(error as? OrganizationVaultError, .noMemberRole)
        }
    }

    // MARK: No role word in CellBase

    func testNoRoleIsKnownByItsWordInCellBase() throws {
        let directory = FixtureGroup.packageRoot()
            .appendingPathComponent("Sources/CellBase/Organization", isDirectory: true)
        let files = try XCTUnwrap(FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThanOrEqual(files.count, 20, "looked in \(directory.path)")
        var hits: [String] = []
        for file in files {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
            for (number, line) in lines.enumerated() {
                for word in ["\"owner\"", "\"moderator\"", "\"member\""] where line.contains(word) {
                    // The way a member was admitted is a protocol code the
                    // credential carries (question 11), not a role id.
                    if line.contains("case moderator = \"moderator\"") { continue }
                    hits.append("\(file.lastPathComponent):\(number + 1): \(line.trimmingCharacters(in: .whitespaces))")
                }
            }
        }
        XCTAssertEqual(hits, [], "a role id written as a word")
    }

    // MARK: Helpers

    private typealias Roles = (owner: OrganizationRole, moderator: OrganizationRole, member: OrganizationRole)

    /// The same scenarios under `roles`, as codes that carry no role id.
    private func verdicts(roles: Roles) async throws -> [String] {
        let org = try await makeVault(policy: try ownerGroup(admitsMembers: true, roles: roles), founders: [kjetil])
        var out: [String] = []
        func code(_ error: Error) -> String {
            let text = String(describing: error)
            if let vaultError = error as? OrganizationVaultError {
                switch vaultError {
                case .notAMembershipCredential: return "notAMembershipCredential"
                default: return text
                }
            }
            return text
        }
        func attempt(_ label: String, _ body: () async throws -> String) async {
            do {
                out.append("\(label):\(try await body())")
            } catch {
                out.append("\(label):\(code(error))")
            }
        }
        func lastRule() async -> String { await org.journal.last?.ruleID ?? "?" }
        let researcher = try await identity("researcher")

        var issuedRole: VCClaim?
        await attempt("issue-by-owner") {
            let (p, c) = try await org.proposeRole(subject: try self.d(researcher), role: TestRole.researcher, cohort: nil,
                                                   validUntil: "2027-06-30", proposer: try self.d(self.kjetil), now: self.t0)
            issuedRole = try await org.issueRole(credential: c, bundle: try await self.approve(p, by: [(self.kjetil, roles.owner)]), now: self.t0)
            return "met:\(await lastRule())"
        }
        await attempt("issue-by-moderator") {
            let (p, c) = try await org.proposeRole(subject: try self.d(self.student), role: TestRole.supervisor, cohort: nil,
                                                   validUntil: "2027-06-30", proposer: try self.d(self.moderator), now: self.t0)
            _ = try await org.issueRole(credential: c, bundle: try await self.approve(p, by: [(self.moderator, roles.moderator)]), now: self.t0)
            return "met:\(await lastRule())"
        }
        var admitted: VCClaim?
        await attempt("admit-by-moderator") {
            let (p, c) = try await org.proposeMembership(subject: try self.d(self.student), admittedVia: .moderator,
                                                         validUntil: "2027-06-30", proposer: try self.d(self.moderator), now: self.t0)
            let signed = try await org.admitMember(credential: c, bundle: try await self.approve(p, by: [(self.moderator, roles.moderator)]), now: self.t0)
            admitted = signed
            let isMember = signed.credentialSubject[OrganizationRoleCredential.Field.role] == .string(roles.member.rawValue)
            return "met:\(await lastRule()):\(isMember ? "member-role" : "other-role")"
        }
        await attempt("admit-by-owner") {
            let (p, c) = try await org.proposeMembership(subject: try self.d(researcher), admittedVia: .moderator,
                                                         validUntil: "2027-06-30", proposer: try self.d(self.kjetil), now: self.t0)
            let signed = try await org.admitMember(credential: c, bundle: try await self.approve(p, by: [(self.kjetil, roles.owner)]), now: self.t0)
            let isMember = signed.credentialSubject[OrganizationRoleCredential.Field.role] == .string(roles.member.rawValue)
            return "met:\(await lastRule()):\(isMember ? "member-role" : "other-role")"
        }
        await attempt("amend-by-moderator") {
            let current = await org.policy
            var next = current
            next.version += 1
            next.previousPolicyHash = try current.policyHash()
            next.members.removeAll { $0.identity.uuid == (try? self.d(self.moderator).uuid) }
            let p = try await org.proposeAmendment(next: next, proposer: try self.d(self.moderator), now: self.t0)
            try await org.amend(to: next, bundle: try await self.approve(p, by: [(self.moderator, roles.moderator)]), now: self.t0)
            return "met:\(await lastRule())"
        }
        await attempt("admit-other-role") {
            let (p, c) = try await org.proposeMembership(subject: try self.d(self.petter), admittedVia: .moderator,
                                                         validUntil: "2027-06-30", proposer: try self.d(self.moderator), now: self.t0)
            var other = c
            other.credentialSubject[OrganizationRoleCredential.Field.role] = .string(TestRole.supervisor)
            _ = try await org.admitMember(credential: other, bundle: try await self.approve(p, by: [(self.moderator, roles.moderator)]), now: self.t0)
            return "signed"
        }
        await attempt("issue-member-role") {
            let (p, c) = try await org.proposeMembership(subject: try self.d(self.petter), admittedVia: .moderator,
                                                         validUntil: "2027-06-30", proposer: try self.d(self.kjetil), now: self.t0)
            _ = try await org.issueRole(credential: c, bundle: try await self.approve(p, by: [(self.kjetil, roles.owner)]), now: self.t0)
            return "signed"
        }
        await attempt("revoke-membership") {
            let member = try XCTUnwrap(admitted)
            let (p, list) = try await org.proposeMembershipRevocation(credentialIDs: [member.id], proposer: try self.d(self.moderator), now: self.t0)
            _ = try await org.revokeMembership(list: list, bundle: try await self.approve(p, by: [(self.moderator, roles.moderator)]), now: self.t0)
            return "met:\(await lastRule())"
        }
        await attempt("revoke-role-as-membership") {
            let role = try XCTUnwrap(issuedRole)
            _ = try await org.proposeMembershipRevocation(credentialIDs: [role.id], proposer: try self.d(self.moderator), now: self.t0)
            return "proposed"
        }
        return out
    }

    private func ownerGroup(
        admitsMembers: Bool,
        roles: Roles = (TestRole.owner, TestRole.moderator, TestRole.member),
        version: Int = 1,
        previous: Data? = nil
    ) throws -> GovernancePolicy {
        try GovernancePolicy.ownerGroup(
            policyID: anchorID, version: version, previousPolicyHash: previous,
            owners: [try d(kjetil)], agreement: .rolesOneGovernanceAll,
            ownerRoleID: roles.owner,
            moderatorRoleID: admitsMembers ? roles.moderator : nil,
            memberRoleID: admitsMembers ? roles.member : nil,
            validFrom: iso(Date(timeIntervalSince1970: 1_700_000_000)),
            moderators: admitsMembers ? [try d(moderator)] : [], admitsMembers: admitsMembers)
    }

    private func makeVault(policy: GovernancePolicy? = nil, founders: [Identity]? = nil) async throws -> OrganizationVault {
        let v1 = try policy ?? ownerGroup(admitsMembers: true)
        let signers = founders ?? [kjetil]
        var seal = OrganizationGenesisSeal(
            anchorID: anchorID, displayName: "Role node group", initialPolicyHash: try v1.policyHash(),
            custodianKey: try d(custodianIdentity), founders: try signers.map(d), sealedAt: iso(t0))
        for founder in signers {
            try await seal.sign(as: founder, now: t0)
        }
        return try await OrganizationVault(
            seal: seal, initialPolicy: v1,
            custodian: SoftwareOrganizationKeyCustodian(identity: custodianIdentity), credentialType: credentialType)
    }

    private func approve(_ proposal: OrganizationActionProposal, by approvers: [(Identity, OrganizationRole)]) async throws -> ApprovalBundle {
        var approvals: [OrganizationApproval] = []
        let at = ISO8601DateFormatter().date(from: proposal.createdAt) ?? t0
        for (approver, role) in approvers {
            approvals.append(try await OrganizationApproval.signed(proposal: proposal, approver: approver, role: role, now: at))
        }
        return ApprovalBundle(proposal: proposal, approvals: approvals)
    }

    private func assertVault<T>(_ expected: OrganizationVaultError, file: StaticString = #filePath, line: UInt = #line,
                                _ body: () async throws -> T) async {
        do {
            _ = try await body()
            XCTFail("expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? OrganizationVaultError, expected, file: file, line: line)
        }
    }

    private func d(_ identity: Identity) throws -> IdentityPublicKeyDescriptor {
        try IdentityLinkProtocolService.descriptor(for: identity)
    }

    private func iso(_ date: Date) -> String { IdentityLinkProtocolService.iso8601(date) }
}
