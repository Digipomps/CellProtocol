// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@_spi(HAVENRuntime) @testable import CellBase

/// What an informal group needs from the organization model: a founder who is
/// not an owner, owners who come and go without the rules changing, rules that
/// count every owner, a rule that gives one role only, and a vault that signs
/// access to a cell the group owns. PDD_gruppeeid-celle_2026-11-18, tests
/// test.group.founder-not-member, test.group.informal-template,
/// test.group.membership-by-rule and the vault half of test.group.member-access.
final class OrganizationGiverCircleTests: XCTestCase {
    private var vault: EphemeralIdentityVault!
    private var kari: Identity!       // owner of the wish list; inviter, never a giver
    private var anne: Identity!
    private var bjorn: Identity!
    private var cecilie: Identity!
    private var david: Identity!
    private var newcomer: Identity!
    private var outsider: Identity!
    private var custodianIdentity: Identity!
    private var previousDefaultVault: IdentityVaultProtocol?
    private var previousDebugAccess = false
    private let anchorID = "entity:giverkrets-test"
    private let credentialType = "GiverCircleRoleCredential"
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private let early = Date(timeIntervalSince1970: 1_700_000_000)

    override func setUp() async throws {
        vault = EphemeralIdentityVault()
        kari = try await identity("kari")
        anne = try await identity("anne")
        bjorn = try await identity("bjorn")
        cecilie = try await identity("cecilie")
        david = try await identity("david")
        newcomer = try await identity("newcomer")
        outsider = try await identity("outsider")
        custodianIdentity = try await identity("circle-vault")
        previousDefaultVault = CellBase.defaultIdentityVault
        previousDebugAccess = CellBase.debugValidateAccessForEverything
    }

    override func tearDown() async throws {
        CellBase.defaultIdentityVault = previousDefaultVault
        CellBase.debugValidateAccessForEverything = previousDebugAccess
    }

    // MARK: test.group.founder-not-member

    func testInviterFoundsCircleWithNoOwners() async throws {
        let (seal, policy) = try await genesis()
        XCTAssertNoThrow(try seal.verify(initialPolicy: policy))
        XCTAssertTrue(policy.owners.isEmpty)
        XCTAssertEqual(policy.members.map(\.roles), [[.inviter]])
        let org = try await OrganizationVault(seal: seal, initialPolicy: policy,
            custodian: SoftwareOrganizationKeyCustodian(identity: custodianIdentity), credentialType: credentialType)
        let chained = try await org.verifyChain()
        XCTAssertEqual(chained, policy)
    }

    func testSealThatNamesNoFoundingRoleStillRequiresFoundersToBeOwners() async throws {
        let policy = GovernancePolicy.giverCircle(policyID: anchorID, inviter: try d(kari), validFrom: iso(early))
        var seal = try makeSeal(policy: policy, founders: [kari], founderRole: nil)
        try await seal.sign(as: kari, now: t0)
        XCTAssertThrowsError(try seal.verify(initialPolicy: policy)) {
            XCTAssertEqual($0 as? OrganizationGenesisError, .founderNotOwner(self.kari.uuid))
        }
    }

    func testFoundingRoleLetsNobodyBeOwnerWithoutSigning() async throws {
        // An owner in v1 who has not signed.
        var withOwner = GovernancePolicy.giverCircle(policyID: anchorID, inviter: try d(kari), validFrom: iso(early))
        withOwner.members.append(OrganizationMember(identity: try d(anne), roles: [.owner], validFrom: iso(early)))
        var seal = try makeSeal(policy: withOwner, founders: [kari], founderRole: .inviter)
        try await seal.sign(as: kari, now: t0)
        XCTAssertThrowsError(try seal.verify(initialPolicy: withOwner)) {
            XCTAssertEqual($0 as? OrganizationGenesisError, .ownerNotFounder(self.anne.uuid))
        }

        // A founder who does not hold the founding role.
        let plain = GovernancePolicy.giverCircle(policyID: anchorID, inviter: try d(kari), validFrom: iso(early))
        var byAnne = try makeSeal(policy: plain, founders: [anne], founderRole: .inviter)
        try await byAnne.sign(as: anne, now: t0)
        XCTAssertThrowsError(try byAnne.verify(initialPolicy: plain)) {
            XCTAssertEqual($0 as? OrganizationGenesisError, .founderLacksFoundingRole(self.anne.uuid))
        }

        // A second inviter in v1 who has not signed.
        var twoInviters = plain
        twoInviters.members.append(OrganizationMember(identity: try d(bjorn), roles: [.inviter], validFrom: iso(early)))
        var byKari = try makeSeal(policy: twoInviters, founders: [kari], founderRole: .inviter)
        try await byKari.sign(as: kari, now: t0)
        XCTAssertThrowsError(try byKari.verify(initialPolicy: twoInviters)) {
            XCTAssertEqual($0 as? OrganizationGenesisError, .foundingRoleHolderNotFounder(self.bjorn.uuid))
        }
    }

    func testFieldsAddedHereAreAbsentFromTheEncodingWhenUnused() async throws {
        let owners = try GovernancePolicy.ownerGroup(policyID: anchorID, owners: [try d(anne)],
            agreement: .rolesOneGovernanceAll, validFrom: iso(early))
        let policyText = String(decoding: try owners.canonicalPayloadData(), as: UTF8.self)
        XCTAssertFalse(policyText.contains("roleScope"))
        XCTAssertFalse(policyText.contains("everyHolder"))
        XCTAssertFalse(policyText.contains("cellAccessRole"))
        var seal = try makeSeal(policy: owners, founders: [anne], founderRole: nil)
        try await seal.sign(as: anne, now: t0)
        XCTAssertFalse(String(decoding: try seal.canonicalPayloadData(), as: UTF8.self).contains("founderRole"))
        XCTAssertNoThrow(try seal.verify(initialPolicy: owners))
        let plain = try proposal(under: owners, action: OrganizationActionClass.roleIssue, payload: Data(repeating: 1, count: 32))
        XCTAssertFalse(String(decoding: try plain.canonicalPayloadData(), as: UTF8.self).contains("subjectRoles"))
        let org = try await OrganizationVault(seal: seal, initialPolicy: owners,
            custodian: SoftwareOrganizationKeyCustodian(identity: custodianIdentity), credentialType: credentialType)
        let fresh = await org.snapshot()
        let stored = try JSONEncoder().encode(fresh)
        XCTAssertFalse(String(decoding: stored, as: UTF8.self).contains("cellAccess"))
        // A vault under an owner-group policy names no roles in its proposals.
        let (roleProposal, _) = try await org.proposeRole(subject: try d(bjorn), role: "researcher", cohort: nil,
            validUntil: "2027-12-24", proposer: try d(anne), now: t0)
        XCTAssertNil(roleProposal.subjectRoles)
    }

    // MARK: test.group.informal-template / test.cell.contract-fixtures

    private struct Case {
        var id: String
        var owners: [String]
        var action: String
        var approvers: [String]
        var subject: String?
        var role: String?
        var frozen = false
        var accepted: Bool
        var rule: String?
    }

    /// The 30 cases of contract/fixtures/giverkrets_tilfeller_v0.json in
    /// PDD_gruppeeid-celle_2026-11-18 (as of 2026-12-10), generated from that file. K is the inviter, A–D are givers, X is
    /// nobody. One case is not decided here: a frozen circle is a state the
    /// cell checks before it asks, not a rule (work package AP8 of that PDD).
    private let cases: [Case] = [
        Case(id: "stiftet-ingen-givere-kari-slipper-inn", owners: [], action: "owner.add", approvers: ["K"], accepted: true, rule: "slipp-inn"),
        Case(id: "kari-slipper-inn-nr-to", owners: ["A"], action: "cell.admit", approvers: ["K"], accepted: true, rule: "slipp-inn"),
        Case(id: "kari-tar-ikke-ut-av-cellen", owners: ["A", "B"], action: "cell.remove", approvers: ["K"], accepted: false),
        Case(id: "en-giver-alene-slipper-ikke-inn", owners: ["A", "B"], action: "owner.add", approvers: ["A"], accepted: false),
        Case(id: "to-givere-slipper-inn", owners: ["A", "B"], action: "owner.add", approvers: ["A", "B"], accepted: true, rule: "slipp-inn"),
        Case(id: "samme-giver-to-ganger", owners: ["A", "B"], action: "owner.add", approvers: ["A", "A"], accepted: false),
        Case(id: "kari-endrer-ikke-reglene", owners: ["A", "B"], action: "policy.amend", approvers: ["K"], accepted: false),
        Case(id: "kari-og-en-giver-endrer-ikke-reglene", owners: ["A", "B"], action: "policy.amend", approvers: ["K", "A"], accepted: false),
        Case(id: "alle-giverne-endrer-reglene", owners: ["A", "B", "C"], action: "policy.amend", approvers: ["A", "B", "C"], accepted: true, rule: "regler"),
        Case(id: "to-av-tre-endrer-ikke-reglene", owners: ["A", "B", "C"], action: "policy.amend", approvers: ["A", "B"], accepted: false),
        Case(id: "ingen-givere-ingen-regelendring", owners: [], action: "policy.amend", approvers: ["K"], accepted: false),
        Case(id: "giver-melder-seg-ut", owners: ["A", "B"], action: "owner.leave", approvers: ["A"], subject: "A", accepted: true, rule: "meld-ut"),
        Case(id: "giver-melder-ikke-ut-en-annen", owners: ["A", "B"], action: "owner.leave", approvers: ["A"], subject: "B", accepted: false),
        Case(id: "kari-melder-ikke-ut-noen-som-seg-selv", owners: ["A"], action: "owner.leave", approvers: ["K"], subject: "A", accepted: false),
        Case(id: "utenforstaaende-godkjenner", owners: ["A", "B"], action: "cell.admit", approvers: ["X"], accepted: false),
        Case(id: "ukjent-handling", owners: ["A"], action: "payment", approvers: ["K"], accepted: false),
        Case(id: "fryst-ingen-innslipp", owners: [], action: "owner.add", approvers: ["K"], frozen: true, accepted: false),
        Case(id: "to-givere-tar-ut-en-tredje", owners: ["A", "B", "C"], action: "owner.remove", approvers: ["A", "B"], accepted: true, rule: "ta-ut"),
        Case(id: "kari-tar-ikke-ut-siste-giver", owners: ["A"], action: "owner.remove", approvers: ["K"], accepted: false),
        Case(id: "en-giver-alene-tar-ikke-ut", owners: ["A", "B", "C"], action: "owner.remove", approvers: ["A"], accepted: false),
        Case(id: "eneste-giver-endrer-ikke-reglene", owners: ["A"], action: "policy.amend", approvers: ["A"], accepted: false),
        Case(id: "to-givere-endrer-reglene", owners: ["A", "B"], action: "policy.amend", approvers: ["A", "B"], accepted: true, rule: "regler"),
        Case(id: "tre-av-fire-endrer-ikke-reglene", owners: ["A", "B", "C", "D"], action: "policy.amend", approvers: ["A", "B", "C"], accepted: false),
        Case(id: "kari-gir-giverrollen", owners: ["A"], action: "role.issue", approvers: ["K"], role: "giver", accepted: true, rule: "slipp-inn"),
        Case(id: "kari-gir-ikke-en-annen-rolle", owners: ["A"], action: "role.issue", approvers: ["K"], role: "owner-admin", accepted: false),
        Case(id: "kari-trekker-ikke-giverrollen", owners: ["A", "B"], action: "role.revoke", approvers: ["K"], role: "giver", accepted: false),
        Case(id: "to-givere-tar-ut-av-cellen", owners: ["A", "B", "C"], action: "cell.remove", approvers: ["A", "B"], accepted: true, rule: "ta-ut"),
        Case(id: "to-givere-trekker-giverrollen", owners: ["A", "B"], action: "role.revoke", approvers: ["A", "B"], role: "giver", accepted: true, rule: "ta-ut"),
        Case(id: "kari-og-en-giver-tar-ikke-ut", owners: ["A", "B"], action: "owner.remove", approvers: ["K", "A"], accepted: false),
        Case(id: "eneste-giver-kan-ikke-tas-ut", owners: ["A"], action: "owner.remove", approvers: ["A"], accepted: false),
    ]

    func testContractCasesOfTheGiverCircle() async throws {
        XCTAssertEqual(cases.count, 30)
        XCTAssertEqual(cases.filter(\.frozen).map(\.id), ["fryst-ingen-innslipp"])
        for item in cases where item.frozen == false {
            let outcome = try await decide(item)
            XCTAssertEqual(outcome.accepted, item.accepted, "\(item.id): \(outcome.reason)")
            if item.accepted { XCTAssertEqual(outcome.rule, item.rule, item.id) }
        }
    }

    // MARK: test.group.membership-by-rule

    func testInviterLetsGiversInAndTheVaultJournalsIt() async throws {
        let org = try await makeCircle()
        let first = await org.policy
        let shown = try await org.proposeOwnerChange(next: try first.addingOwner(try d(anne), validFrom: iso(early)),
            actionClass: OrganizationActionClass.ownerAdd, proposer: try d(kari), now: t0)
        XCTAssertTrue(shown.payloadSummary.contains(anne.uuid), "the approver sees the reference, not only a name: \(shown.payloadSummary)")
        try await add(anne, to: org, approvedBy: [kari])
        var owners = await org.policy.owners.map(\.uuid)
        XCTAssertEqual(owners, [anne.uuid])

        // One giver alone lets nobody in.
        await assertVault(.amendment(.approvalsRefused(.clauseNotSatisfied(ruleID: GiverCircleAgreement.admissionRuleID)))) {
            try await self.add(self.bjorn, to: org, approvedBy: [self.anne])
        }
        try await add(bjorn, to: org, approvedBy: [kari])
        try await add(cecilie, to: org, approvedBy: [anne, bjorn])
        owners = await org.policy.owners.map(\.uuid)
        XCTAssertEqual(owners, [anne.uuid, bjorn.uuid, cecilie.uuid])

        let journal = await org.journal
        XCTAssertEqual(journal.map(\.actionClass), [OrganizationActionClass.roleStatusPublish,
            OrganizationActionClass.ownerAdd, OrganizationActionClass.ownerAdd, OrganizationActionClass.ownerAdd])
        XCTAssertEqual(journal.last?.ruleID, GiverCircleAgreement.admissionRuleID)
        XCTAssertEqual(journal.last?.approverUUIDs, [anne.uuid, bjorn.uuid].sorted())
        let intact = await org.journalIsIntact()
        XCTAssertTrue(intact)
        let chained = try await org.verifyChain()
        let inForce = await org.policy
        XCTAssertEqual(chained, inForce)
        XCTAssertEqual(inForce.rules, GiverCircleAgreement.signingRules, "owners came in and the rules did not move")
    }

    func testOwnerChangeCarriesNothingButOneOwner() async throws {
        let org = try await makeCircle()
        let current = await org.policy

        var withRule = try current.addingOwner(try d(anne), validFrom: iso(early))
        withRule.rules[2].anyOf = [ApprovalClause(requirements: [RoleCount(role: .inviter, minimum: 1)])]
        await assertVault(.amendment(.ownerChangeAltersPolicy)) {
            try await self.change(org, to: withRule, OrganizationActionClass.ownerAdd, approvedBy: [self.kari])
        }

        var asInviter = try current.addingOwner(try d(anne), validFrom: iso(early))
        asInviter.members[1].roles = [.inviter]
        await assertVault(.amendment(.ownerChangeNotOneOwner)) {
            try await self.change(org, to: asInviter, OrganizationActionClass.ownerAdd, approvedBy: [self.kari])
        }

        var both = try current.addingOwner(try d(anne), validFrom: iso(early))
        both.members[1].roles = [.owner, .inviter]
        await assertVault(.amendment(.ownerChangeNotOneOwner)) {
            try await self.change(org, to: both, OrganizationActionClass.ownerAdd, approvedBy: [self.kari])
        }

        var two = try current.addingOwner(try d(anne), validFrom: iso(early))
        two.members.append(OrganizationMember(identity: try d(bjorn), roles: [.owner], validFrom: iso(early)))
        await assertVault(.amendment(.ownerChangeNotOneOwner)) {
            try await self.change(org, to: two, OrganizationActionClass.ownerAdd, approvedBy: [self.kari])
        }

        // The inviter cannot be taken out as if she were an owner.
        try await add(anne, to: org, approvedBy: [kari])
        try await add(bjorn, to: org, approvedBy: [kari])
        let withGivers = await org.policy

        // One reference is one giver, and so is one key.
        let again = try withGivers.addingOwner(try d(anne), validFrom: iso(early))
        await assertVault(.amendment(.ownerChangeNotOneOwner)) {
            try await self.change(org, to: again, OrganizationActionClass.ownerAdd, approvedBy: [self.kari])
        }
        var sameKey = try d(anne)
        sameKey.uuid = UUID().uuidString
        let twice = try withGivers.addingOwner(sameKey, validFrom: iso(early))
        await assertVault(.amendment(.ownerChangeNotOneOwner)) {
            try await self.change(org, to: twice, OrganizationActionClass.ownerAdd, approvedBy: [self.kari])
        }
        let withoutInviter = try withGivers.removingOwner(try d(kari))
        await assertVault(.amendment(.ownerChangeNotOneOwner)) {
            try await self.change(org, to: withoutInviter, OrganizationActionClass.ownerRemove, approvedBy: [self.anne, self.bjorn])
        }

        // Each door takes only its own kind of step.
        let plain = try withGivers.addingOwner(try d(cecilie), validFrom: iso(early))
        let ownerProposal = try await org.proposeOwnerChange(next: plain, actionClass: OrganizationActionClass.ownerAdd,
                                                             proposer: try d(kari), now: t0)
        let ownerBundle = try await approve(ownerProposal, by: [kari])
        await assertVault(.actionClassMismatch(expected: OrganizationActionClass.policyAmend, found: OrganizationActionClass.ownerAdd)) {
            try await org.amend(to: plain, bundle: ownerBundle, now: self.t0)
        }
        let amendProposal = try await org.proposeAmendment(next: plain, proposer: try d(anne), now: t0)
        let amendBundle = try await approve(amendProposal, by: [anne, bjorn])
        await assertVault(.actionClassMismatch(expected: "owner.*", found: OrganizationActionClass.policyAmend)) {
            try await org.changeOwners(to: plain, bundle: amendBundle, now: self.t0)
        }
        let untouched = await org.policy
        XCTAssertEqual(untouched, withGivers)
    }

    func testPolicyThatNamesNoOwnerChangeAcceptsNone() async throws {
        // An owner group as built before owner changes existed.
        let owners = try GovernancePolicy.ownerGroup(policyID: anchorID, owners: [try d(anne)],
            agreement: .oneAlone, validFrom: iso(early))
        let grown = try owners.addingOwner(try d(bjorn), validFrom: iso(early))
        let step = try await ownerStep(from: owners, to: grown, OrganizationActionClass.ownerAdd, approvers: [(anne, .owner)])
        XCTAssertThrowsError(try GovernancePolicyChain.verify(step: step, replacing: owners, organizationAnchorID: anchorID)) {
            XCTAssertEqual($0 as? GovernancePolicyChainError, .approvalsRefused(.noRuleCoversAction(OrganizationActionClass.ownerAdd)))
        }

        // "*" covers what the organization signs, not who its owners are.
        let sole = GovernancePolicy.soleProprietorship(policyID: anchorID, owner: try d(anne), validFrom: iso(early))
        let soleGrown = try sole.addingOwner(try d(bjorn), validFrom: iso(early))
        let soleStep = try await ownerStep(from: sole, to: soleGrown, OrganizationActionClass.ownerAdd, approvers: [(anne, .owner)])
        XCTAssertThrowsError(try GovernancePolicyChain.verify(step: soleStep, replacing: sole, organizationAnchorID: anchorID)) {
            XCTAssertEqual($0 as? GovernancePolicyChainError, .approvalsRefused(.noRuleCoversAction(OrganizationActionClass.ownerAdd)))
        }
        // Nor who may enter a cell the organization owns.
        for action in OrganizationActionClass.cellActions {
            let proposal = try self.proposal(under: sole, action: action, payload: Data(repeating: 5, count: 32))
            let bundle = try await sign(proposal, [(anne, .owner)])
            XCTAssertThrowsError(try GovernancePolicyEvaluator.evaluate(policy: sole, bundle: bundle, now: t0), action) {
                XCTAssertEqual($0 as? GovernanceEvaluationError, .noRuleCoversAction(action))
            }
        }
        // What "*" covered before, it still covers.
        let other = try self.proposal(under: sole, action: "contract.sign", payload: Data(repeating: 5, count: 32))
        let otherBundle = try await sign(other, [(anne, .owner)])
        XCTAssertNoThrow(try GovernancePolicyEvaluator.evaluate(policy: sole, bundle: otherBundle, now: t0))
    }

    func testGiverLeavesAloneAndNobodyLeavesForThem() async throws {
        let org = try await makeCircle()
        try await add(anne, to: org, approvedBy: [kari])
        try await add(bjorn, to: org, approvedBy: [kari])
        let current = await org.policy
        let withoutBjorn = try current.removingOwner(try d(bjorn))

        await assertVault(.amendment(.leaverMustApproveAlone(bjorn.uuid))) {
            try await self.change(org, to: withoutBjorn, OrganizationActionClass.ownerLeave, approvedBy: [self.anne])
        }
        await assertVault(.amendment(.leaverMustApproveAlone(bjorn.uuid))) {
            try await self.change(org, to: withoutBjorn, OrganizationActionClass.ownerLeave, approvedBy: [self.kari])
        }
        await assertVault(.amendment(.leaverMustApproveAlone(bjorn.uuid))) {
            try await self.change(org, to: withoutBjorn, OrganizationActionClass.ownerLeave, approvedBy: [self.bjorn, self.anne])
        }
        try await change(org, to: withoutBjorn, OrganizationActionClass.ownerLeave, approvedBy: [bjorn])
        let owners = await org.policy.owners.map(\.uuid)
        XCTAssertEqual(owners, [anne.uuid])
        let journal = await org.journal
        XCTAssertEqual(journal.last?.ruleID, GiverCircleAgreement.leaveRuleID)
        XCTAssertEqual(journal.last?.approverUUIDs, [bjorn.uuid])
    }

    func testRulesChangeNeedsEveryGiver() async throws {
        let org = try await makeCircle()
        for giver in [anne, bjorn, cecilie] { try await add(giver!, to: org, approvedBy: [kari]) }
        let current = await org.policy
        var next = current
        next.version = current.version + 1
        next.previousPolicyHash = try current.policyHash()
        next.rules[0].anyOf = [ApprovalClause(requirements: [RoleCount(role: .owner, minimum: 2)])]

        let two = try await org.proposeAmendment(next: next, proposer: try d(anne), now: t0)
        let twoBundle = try await approve(two, by: [anne, bjorn])
        await assertVault(.amendment(.approvalsRefused(.clauseNotSatisfied(ruleID: GiverCircleAgreement.rulesRuleID)))) {
            try await org.amend(to: next, bundle: twoBundle, now: self.t0)
        }
        let withInviter = try await org.proposeAmendment(next: next, proposer: try d(anne), now: t0)
        let withInviterBundle = try await approve(withInviter, by: [anne, bjorn, kari])
        await assertVault(.amendment(.approvalsRefused(.clauseNotSatisfied(ruleID: GiverCircleAgreement.rulesRuleID)))) {
            try await org.amend(to: next, bundle: withInviterBundle, now: self.t0)
        }
        let all = try await org.proposeAmendment(next: next, proposer: try d(anne), now: t0)
        try await org.amend(to: next, bundle: try await approve(all, by: [anne, bjorn, cecilie]), now: t0)
        let inForce = await org.policy
        XCTAssertEqual(inForce, next)
    }

    func testAdmissionRuleGivesAndTakesBackOnlyTheGiverRole() async throws {
        let org = try await makeCircle()
        try await add(anne, to: org, approvedBy: [kari])

        let (other, otherCredential) = try await org.proposeRole(subject: try d(bjorn), role: "owner-admin", cohort: nil,
            validUntil: "2027-12-24", proposer: try d(kari), now: t0)
        let otherBundle = try await approve(other, by: [kari])
        await assertVault(.refused(.roleOutsideRuleScope(ruleID: GiverCircleAgreement.admissionRuleID))) {
            try await org.issueRole(credential: otherCredential, bundle: otherBundle, now: self.t0)
        }

        let (proposal, credential) = try await org.proposeRole(subject: try d(bjorn), role: GiverCircleAgreement.giverRole,
            cohort: nil, validUntil: "2027-12-24", proposer: try d(kari), now: t0)
        let signed = try await org.issueRole(credential: credential, bundle: try await approve(proposal, by: [kari]), now: t0)
        let verified = try await signed.verify()
        XCTAssertTrue(verified)

        XCTAssertEqual(proposal.subjectRoles, [GiverCircleAgreement.giverRole], "the approvers sign which role it is")

        // The inviter lets in; she does not take out. Two givers take the role back.
        try await add(cecilie, to: org, approvedBy: [kari])
        let (byKari, kariList) = try await org.proposeRevocation(credentialIDs: [signed.id], proposer: try d(kari), now: t0)
        let kariBundle = try await approve(byKari, by: [kari])
        await assertVault(.refused(.clauseNotSatisfied(ruleID: GiverCircleAgreement.removalRuleID))) {
            try await org.revoke(list: kariList, bundle: kariBundle, now: self.t0)
        }
        var (mislabeled, sameList) = try await org.proposeRevocation(credentialIDs: [signed.id], proposer: try d(anne), now: t0)
        mislabeled.subjectRoles = ["owner-admin"]
        let mislabeledBundle = try await approve(mislabeled, by: [anne, cecilie])
        let listForMislabeled = sameList
        await assertVault(.subjectRolesDoNotMatchPayload) {
            try await org.revoke(list: listForMislabeled, bundle: mislabeledBundle, now: self.t0)
        }
        let (revocation, list) = try await org.proposeRevocation(credentialIDs: [signed.id], proposer: try d(anne), now: t0)
        let published = try await org.revoke(list: list, bundle: try await approve(revocation, by: [anne, cecilie]), now: t0)
        XCTAssertEqual(published.revokedCredentialIDs, [signed.id])
    }

    // MARK: test.group.member-access (the vault's half)

    private final class ProbeCell: GeneralCell {
        required init(owner: Identity) async {
            await super.init(owner: owner)
            name = "probe-name"
        }
        required init(from decoder: Decoder) throws { try super.init(from: decoder) }
        override func installCellRuntimeBindingsForAccess() async throws {
            await addInterceptForGet(requester: storedOwnerIdentity, key: "name") { _, _ in
                .string(self.name)
            }
        }
    }

    func testVaultSignsCellAccessThatTheCellAcceptsAndTakesBack() async throws {
        CellBase.debugValidateAccessForEverything = false
        // The host that runs the cell holds no key of the circle.
        CellBase.defaultIdentityVault = EphemeralIdentityVault()
        let org = try await makeCircle()
        for giver in [anne, bjorn, cecilie] { try await add(giver!, to: org, approvedBy: [kari]) }
        let circle = custodianIdentity.publicIdentitySnapshot()
        let cell = await ProbeCell(owner: circle)
        XCTAssertNil(cell.owner.identityVault)
        cell.authorizationClock = { self.t0 }
        cell.agreementTemplate.conditions = []
        cell.agreementTemplate.grants = [Grant(keypath: "name", permission: "r---")]
        cell.agreementTemplate.duration = 3600

        let agreementData = try agreement(owner: circle, subject: anne)
        let proposal = try await org.proposeCellAdmission(agreementData: agreementData, subject: try d(anne),
            cellUUID: cell.uuid, domain: cell.identityDomain, proposer: try d(kari), now: t0)
        XCTAssertTrue(proposal.payloadSummary.contains("name:r---"), proposal.payloadSummary)
        XCTAssertTrue(proposal.payloadSummary.contains(anne.uuid), proposal.payloadSummary)
        // A second approval for the same admission, left unused until Anne has been taken out.
        let unusedProposal = try await org.proposeCellAdmission(agreementData: agreementData, subject: try d(anne),
            cellUUID: cell.uuid, domain: cell.identityDomain, proposer: try d(kari), now: t0)
        let unusedBundle = try await approve(unusedProposal, by: [kari])

        // Only a giver can be let in: not the inviter, though she approves alone, and not a stranger.
        let forKari = try agreement(owner: circle, subject: kari)
        await assertAccess(.subjectNotEligible) {
            try await org.proposeCellAdmission(agreementData: forKari, subject: try self.d(self.kari),
                cellUUID: cell.uuid, domain: cell.identityDomain, proposer: try self.d(self.kari), now: self.t0)
        }
        let kariProposal = OrganizationActionProposal(
            organizationAnchorID: anchorID, policyHash: try await org.policy.policyHash(),
            actionClass: OrganizationActionClass.cellAdmit, payloadHash: Data(repeating: 3, count: 32),
            payloadSummary: "selvskrevet", audience: anchorID, createdAt: iso(t0),
            expiresAt: iso(t0.addingTimeInterval(3_600)), nonce: Data(UUID().uuidString.utf8), proposer: try d(kari))
        let kariBundle = try await approve(kariProposal, by: [kari])
        await assertAccess(.subjectNotEligible) {
            try await org.admitToCell(agreementData: forKari, subject: try self.d(self.kari),
                cellUUID: cell.uuid, domain: cell.identityDomain, bundle: kariBundle, now: self.t0)
        }
        // A giver's reference with another key is not that giver.
        var borrowed = try d(outsider)
        borrowed.uuid = anne.uuid
        let stolen = borrowed
        await assertAccess(.subjectNotEligible) {
            try await org.proposeCellAdmission(agreementData: agreementData, subject: stolen,
                cellUUID: cell.uuid, domain: cell.identityDomain, proposer: try self.d(self.kari), now: self.t0)
        }
        let forStranger = try agreement(owner: circle, subject: outsider)
        await assertAccess(.subjectNotEligible) {
            try await org.proposeCellAdmission(agreementData: forStranger, subject: try self.d(self.outsider),
                cellUUID: cell.uuid, domain: cell.identityDomain, proposer: try self.d(self.kari), now: self.t0)
        }
        let bundle = try await approve(proposal, by: [kari])
        let contractData = try await org.admitToCell(agreementData: agreementData, subject: try d(anne),
            cellUUID: cell.uuid, domain: cell.identityDomain, bundle: bundle, now: t0)
        let contract = try JSONDecoder().decode(Contract.self, from: contractData)

        let admitted = await cell.acceptExternallySignedAgreement(contract, for: anne)
        XCTAssertEqual(admitted, .signed)
        let read = try await cell.get(keypath: "name", requester: anne)
        XCTAssertEqual(read, .string("probe-name"))
        // Approving an admission gave the inviter no access of her own.
        do { _ = try await cell.get(keypath: "name", requester: kari); XCTFail("the inviter read the cell") } catch {}
        // Nobody else can use Anne's contract.
        let byOther = await cell.acceptExternallySignedAgreement(contract, for: bjorn)
        XCTAssertEqual(byOther, .rejected)

        // The same approval signs nothing twice.
        await assertVault(.nonceAlreadyUsed) {
            try await org.admitToCell(agreementData: agreementData, subject: try self.d(self.anne),
                cellUUID: cell.uuid, domain: cell.identityDomain, bundle: bundle, now: self.t0)
        }

        // The organization's own contract with one field changed is no longer its contract.
        var altered = contract
        altered.domain = "another-domain"
        let alteredData = try JSONEncoder().encode(altered)
        await assertAccess(.contractNotSignedByOrganization) {
            try await org.proposeCellRemoval(contractData: alteredData, proposer: try self.d(self.kari), now: self.t0)
        }

        // The inviter lets in; she does not take out. Two givers do.
        let later = t0.addingTimeInterval(10)
        let byKari = try await org.proposeCellRemoval(contractData: contractData, proposer: try d(kari), now: later)
        let kariRemoval = try await approve(byKari, by: [kari])
        await assertVault(.refused(.clauseNotSatisfied(ruleID: GiverCircleAgreement.removalRuleID))) {
            try await org.removeFromCell(contractData: contractData, bundle: kariRemoval, now: later)
        }
        let removal = try await org.proposeCellRemoval(contractData: contractData, proposer: try d(bjorn), now: later)
        let revocationData = try await org.removeFromCell(contractData: contractData,
            bundle: try await approve(removal, by: [bjorn, cecilie]), now: later)
        let revocation = try JSONDecoder().decode(ContractRevocation.self, from: revocationData)
        cell.authorizationClock = { later }
        let revoked = await cell.acceptExternallySignedRevocation(revocation)
        XCTAssertTrue(revoked)
        do { _ = try await cell.get(keypath: "name", requester: anne); XCTFail("read after the revocation") } catch {}

        // The approval from before the removal does not let her back in. A new one does.
        let afterRemoval = later.addingTimeInterval(5)
        await assertAccess(.admissionOlderThanRemoval) {
            try await org.admitToCell(agreementData: agreementData, subject: try self.d(self.anne),
                cellUUID: cell.uuid, domain: cell.identityDomain, bundle: unusedBundle, now: afterRemoval)
        }
        var journal = await org.journal
        XCTAssertEqual(journal.suffix(2).map(\.actionClass), [OrganizationActionClass.cellAdmit, OrganizationActionClass.cellRemove])
        let muchLater = later.addingTimeInterval(120)
        let again = try await org.proposeCellAdmission(agreementData: agreementData, subject: try d(anne),
            cellUUID: cell.uuid, domain: cell.identityDomain, proposer: try d(kari), now: muchLater)
        let secondData = try await org.admitToCell(agreementData: agreementData, subject: try d(anne),
            cellUUID: cell.uuid, domain: cell.identityDomain, bundle: try await approve(again, by: [kari]), now: muchLater)
        cell.authorizationClock = { muchLater }
        let readmitted = await cell.acceptExternallySignedAgreement(try JSONDecoder().decode(Contract.self, from: secondData), for: anne)
        XCTAssertEqual(readmitted, .signed, "a contract signed after the cell's cutoff lets her in again")
        journal = await org.journal
        XCTAssertEqual(journal.suffix(3).map(\.actionClass),
            [OrganizationActionClass.cellAdmit, OrganizationActionClass.cellRemove, OrganizationActionClass.cellAdmit])
        let intact = await org.journalIsIntact()
        XCTAssertTrue(intact)
    }

    func testVaultSignsOnlyTheCellAccessThatWasApproved() async throws {
        let org = try await makeCircle()
        try await add(anne, to: org, approvedBy: [kari])
        try await add(bjorn, to: org, approvedBy: [kari])
        try await add(cecilie, to: org, approvedBy: [kari])
        let circle = custodianIdentity.publicIdentitySnapshot()
        let cellUUID = UUID().uuidString
        let agreementData = try agreement(owner: circle, subject: anne)

        // Approved for Anne, asked for Bjørn.
        let proposal = try await org.proposeCellAdmission(agreementData: agreementData, subject: try d(anne),
            cellUUID: cellUUID, domain: "private", proposer: try d(kari), now: t0)
        let bundle = try await approve(proposal, by: [kari])
        let forBjorn = try agreement(owner: circle, subject: bjorn)
        await assertVault(.payloadDoesNotMatchApprovedHash) {
            try await org.admitToCell(agreementData: forBjorn, subject: try self.d(self.bjorn),
                cellUUID: cellUUID, domain: "private", bundle: bundle, now: self.t0)
        }
        // Approved for one cell, asked for another.
        await assertVault(.payloadDoesNotMatchApprovedHash) {
            try await org.admitToCell(agreementData: agreementData, subject: try self.d(self.anne),
                cellUUID: UUID().uuidString, domain: "private", bundle: bundle, now: self.t0)
        }
        // Approved with read, asked with write.
        let wider = try agreement(owner: circle, subject: anne, permission: "rw--")
        await assertVault(.payloadDoesNotMatchApprovedHash) {
            try await org.admitToCell(agreementData: wider, subject: try self.d(self.anne),
                cellUUID: cellUUID, domain: "private", bundle: bundle, now: self.t0)
        }
        // One giver alone lets nobody into the cell.
        let alone = try await approve(proposal, by: [anne])
        await assertVault(.refused(.clauseNotSatisfied(ruleID: GiverCircleAgreement.admissionRuleID))) {
            try await org.admitToCell(agreementData: agreementData, subject: try self.d(self.anne),
                cellUUID: cellUUID, domain: "private", bundle: alone, now: self.t0)
        }

        // An agreement owned by somebody else, though it names the circle and Anne as its parties; and one that is not signed.
        let kariOwned = Agreement(owner: kari.publicIdentitySnapshot())
        kariOwned.state = .signed
        kariOwned.signatories = [circle, anne.publicIdentitySnapshot()]
        kariOwned.conditions = []
        kariOwned.grants = [Grant(keypath: "name", permission: "r---")]
        kariOwned.duration = 600
        let foreign = try JSONEncoder().encode(kariOwned)
        await assertAccess(.agreementNotOwnedByOrganization) {
            try await org.proposeCellAdmission(agreementData: foreign, subject: try self.d(self.anne),
                cellUUID: cellUUID, domain: "private", proposer: try self.d(self.kari), now: self.t0)
        }
        let template = try agreement(owner: circle, subject: anne, state: .template)
        await assertAccess(.agreementNotSigned) {
            try await org.proposeCellAdmission(agreementData: template, subject: try self.d(self.anne),
                cellUUID: cellUUID, domain: "private", proposer: try self.d(self.kari), now: self.t0)
        }
        // An agreement that lasts no time.
        let noTime = try agreement(owner: circle, subject: anne, duration: 0)
        await assertAccess(.agreementDurationInvalid) {
            try await org.proposeCellAdmission(agreementData: noTime, subject: try self.d(self.anne),
                cellUUID: cellUUID, domain: "private", proposer: try self.d(self.kari), now: self.t0)
        }
        // The subject is not a party to the agreement.
        await assertAccess(.signatoriesIncomplete) {
            try await org.proposeCellAdmission(agreementData: agreementData, subject: try self.d(self.cecilie),
                cellUUID: cellUUID, domain: "private", proposer: try self.d(self.kari), now: self.t0)
        }

        // A contract another key signed is not this organization's to revoke.
        let foreignAgreement = Agreement(owner: kari.publicIdentitySnapshot())
        foreignAgreement.state = .signed
        foreignAgreement.signatories = [kari.publicIdentitySnapshot(), anne.publicIdentitySnapshot()]
        foreignAgreement.conditions = []
        foreignAgreement.duration = 600
        let foreignContract = try await Contract.signed(agreement: foreignAgreement, issuer: kari,
            subject: anne.publicIdentitySnapshot(), domain: "private", issuedAt: t0, targetCellUUID: cellUUID)
        let foreignData = try JSONEncoder().encode(foreignContract)
        await assertAccess(.contractNotSignedByOrganization) {
            try await org.proposeCellRemoval(contractData: foreignData, proposer: try self.d(self.kari), now: self.t0)
        }
        let journal = await org.journal
        XCTAssertFalse(journal.contains { OrganizationActionClass.cellActions.contains($0.actionClass) }, "nothing was signed")
    }

    func testApprovedHashCoversSubjectCellDomainGrantsAndDuration() async throws {
        let circle = custodianIdentity.publicIdentitySnapshot()
        let both = Agreement(owner: circle)
        both.state = .signed
        both.signatories = [circle, anne.publicIdentitySnapshot(), bjorn.publicIdentitySnapshot()]
        both.conditions = []
        both.grants = [Grant(keypath: "name", permission: "r---")]
        both.duration = 600
        let data = try JSONEncoder().encode(both)
        let cellUUID = UUID().uuidString
        func hash(_ agreementData: Data, _ subject: Identity, cell: String, domain: String) throws -> Data {
            try OrganizationCellAdmission.describing(agreementData: agreementData, subject: try d(subject), cellUUID: cell,
                domain: domain, organizationAnchorID: anchorID, custodianKey: try d(custodianIdentity)).admission.payloadHash()
        }
        let base = try hash(data, anne, cell: cellUUID, domain: "private")
        XCTAssertEqual(base, try hash(data, anne, cell: cellUUID, domain: "private"), "the same request gives the same hash")
        // One thing changed at a time. The agreement and its grant keep their identifiers; the wider permission is a new one.
        XCTAssertNotEqual(base, try hash(data, bjorn, cell: cellUUID, domain: "private"), "subject")
        XCTAssertNotEqual(base, try hash(data, anne, cell: UUID().uuidString, domain: "private"), "cell")
        XCTAssertNotEqual(base, try hash(data, anne, cell: cellUUID, domain: "other"), "domain")
        let longer = try JSONDecoder().decode(Agreement.self, from: data)
        longer.duration = 1_200
        XCTAssertNotEqual(base, try hash(try JSONEncoder().encode(longer), anne, cell: cellUUID, domain: "private"), "duration")
        let wider = try JSONDecoder().decode(Agreement.self, from: data)
        wider.grants[0].permission = Permission("rw--")
        XCTAssertNotEqual(base, try hash(try JSONEncoder().encode(wider), anne, cell: cellUUID, domain: "private"), "grant")
    }

    // MARK: test.group.membership-by-rule (what the reviewer asked for, 2026-11-27)

    func testEveryGiverMeansThoseWhoAreGiversNow() async throws {
        // Cecilie's time as giver ran out; she approved while it lasted. Bjørn is still a giver and has not approved.
        var policy = try circle([anne, bjorn])
        policy.members.append(OrganizationMember(identity: try d(cecilie), roles: [.owner],
            validFrom: iso(early), validUntil: iso(t0.addingTimeInterval(-30))))
        let proposal = try self.proposal(under: policy, action: OrganizationActionClass.policyAmend, payload: Data(repeating: 9, count: 32))
        let fromAnne = try await OrganizationApproval.signed(proposal: proposal, approver: anne, role: .owner, now: t0)
        let fromCecilie = try await OrganizationApproval.signed(proposal: proposal, approver: cecilie, role: .owner,
                                                                now: t0.addingTimeInterval(-45))
        let fromBjorn = try await OrganizationApproval.signed(proposal: proposal, approver: bjorn, role: .owner, now: t0)
        XCTAssertThrowsError(try GovernancePolicyEvaluator.evaluate(
            policy: policy, bundle: ApprovalBundle(proposal: proposal, approvals: [fromAnne, fromCecilie]), now: t0)) {
            XCTAssertEqual($0 as? GovernanceEvaluationError, .clauseNotSatisfied(ruleID: GiverCircleAgreement.rulesRuleID))
        }
        let used = try GovernancePolicyEvaluator.evaluate(
            policy: policy, bundle: ApprovalBundle(proposal: proposal, approvals: [fromAnne, fromBjorn]), now: t0)
        XCTAssertEqual(used.approverUUIDs, [anne.uuid, bjorn.uuid].sorted())
    }

    func testNewOwnerIsOwnerFromTheProposalAndUntilTakenOut() async throws {
        let org = try await makeCircle()
        let current = await org.policy
        let later = try current.addingOwner(try d(anne), validFrom: "2999-01-01T00:00:00Z")
        await assertVault(.amendment(.newOwnerValidityRefused(anne.uuid))) {
            try await self.change(org, to: later, OrganizationActionClass.ownerAdd, approvedBy: [self.kari])
        }
        let unreadable = try current.addingOwner(try d(anne), validFrom: "x")
        await assertVault(.amendment(.newOwnerValidityRefused(anne.uuid))) {
            try await self.change(org, to: unreadable, OrganizationActionClass.ownerAdd, approvedBy: [self.kari])
        }
        var limited = try current.addingOwner(try d(anne), validFrom: iso(early))
        limited.members[1].validUntil = iso(t0.addingTimeInterval(86_400))
        await assertVault(.amendment(.newOwnerValidityRefused(anne.uuid))) {
            try await self.change(org, to: limited, OrganizationActionClass.ownerAdd, approvedBy: [self.kari])
        }
        let untouched = await org.policy
        XCTAssertEqual(untouched, current)
    }

    func testRuleWithARoleScopeSignsNothingBesideTheRole() async throws {
        let org = try await makeCircle()
        try await add(anne, to: org, approvedBy: [kari])
        // The inviter writes her own proposal for a "giver" credential with one more claim in it.
        var (_, credential) = try await org.proposeRole(subject: try d(bjorn), role: GiverCircleAgreement.giverRole,
            cohort: nil, validUntil: "2027-12-24", proposer: try d(kari), now: t0)
        credential.credentialSubject["level"] = .string("admin")
        let circleName = await org.displayName
        let proposal = OrganizationActionProposal(
            organizationAnchorID: anchorID, policyHash: try await org.policy.policyHash(),
            actionClass: OrganizationActionClass.roleIssue,
            payloadHash: try OrganizationRoleCredential.payloadHash(of: credential),
            payloadSummary: OrganizationRoleCredential.summary(of: credential, displayName: circleName),
            audience: anchorID, createdAt: iso(t0), expiresAt: iso(t0.addingTimeInterval(3_600)),
            nonce: Data(UUID().uuidString.utf8), proposer: try d(kari), subjectRoles: [GiverCircleAgreement.giverRole])
        let bundle = try await approve(proposal, by: [kari])
        let extended = credential
        await assertVault(.refused(.roleOutsideRuleScope(ruleID: GiverCircleAgreement.admissionRuleID))) {
            try await org.issueRole(credential: extended, bundle: bundle, now: self.t0)
        }
        // A proposal that says «giver» for a credential that says something else.
        let (_, other) = try await org.proposeRole(subject: try d(bjorn), role: "owner-admin",
            cohort: nil, validUntil: "2027-12-24", proposer: try d(kari), now: t0)
        let mislabeled = OrganizationActionProposal(
            organizationAnchorID: anchorID, policyHash: try await org.policy.policyHash(),
            actionClass: OrganizationActionClass.roleIssue,
            payloadHash: try OrganizationRoleCredential.payloadHash(of: other),
            payloadSummary: OrganizationRoleCredential.summary(of: other, displayName: circleName),
            audience: anchorID, createdAt: iso(t0), expiresAt: iso(t0.addingTimeInterval(3_600)),
            nonce: Data(UUID().uuidString.utf8), proposer: try d(kari), subjectRoles: [GiverCircleAgreement.giverRole])
        let mislabeledBundle = try await approve(mislabeled, by: [kari])
        await assertVault(.subjectRolesDoNotMatchPayload) {
            try await org.issueRole(credential: other, bundle: mislabeledBundle, now: self.t0)
        }
        let issued = await org.issued
        XCTAssertTrue(issued.isEmpty)
    }

    // MARK: restart (the vault's store and restore, CellProtocol #119)

    func testRestartedVaultAccountsForOwnerChangesRolesAndCellAccess() async throws {
        let (seal, policy) = try await genesis()
        let custodian = SoftwareOrganizationKeyCustodian(identity: custodianIdentity)
        let org = try await OrganizationVault(seal: seal, initialPolicy: policy, custodian: custodian, credentialType: credentialType)
        for giver in [anne, bjorn, cecilie] { try await add(giver!, to: org, approvedBy: [kari]) }
        let (roleProposal, credential) = try await org.proposeRole(subject: try d(anne), role: GiverCircleAgreement.giverRole,
            cohort: nil, validUntil: "2027-12-24", proposer: try d(kari), now: t0)
        _ = try await org.issueRole(credential: credential, bundle: try await approve(roleProposal, by: [kari]), now: t0)
        let circle = custodianIdentity.publicIdentitySnapshot()
        let cellUUID = UUID().uuidString
        let agreementData = try agreement(owner: circle, subject: anne)
        let admission = try await org.proposeCellAdmission(agreementData: agreementData, subject: try d(anne),
            cellUUID: cellUUID, domain: "private", proposer: try d(kari), now: t0)
        let unusedAdmission = try await org.proposeCellAdmission(agreementData: agreementData, subject: try d(anne),
            cellUUID: cellUUID, domain: "private", proposer: try d(kari), now: t0)
        let unusedBundle = try await approve(unusedAdmission, by: [kari])
        let contractData = try await org.admitToCell(agreementData: agreementData, subject: try d(anne),
            cellUUID: cellUUID, domain: "private", bundle: try await approve(admission, by: [kari]), now: t0)
        let later = t0.addingTimeInterval(10)
        let removal = try await org.proposeCellRemoval(contractData: contractData, proposer: try d(bjorn), now: later)
        _ = try await org.removeFromCell(contractData: contractData, bundle: try await approve(removal, by: [bjorn, cecilie]), now: later)
        try await change(org, to: try await org.policy.removingOwner(try d(cecilie)), OrganizationActionClass.ownerLeave, approvedBy: [cecilie])

        let snapshot = await org.snapshot()
        XCTAssertEqual(snapshot.cellAccess?.count, 2)
        let wire = try JSONDecoder().decode(OrganizationVaultSnapshot.self, from: JSONEncoder().encode(snapshot))
        let restored = try await OrganizationVault(restoring: wire, expectedSealHash: try seal.sealHash(),
            credentialType: credentialType, custodian: custodian)
        let before = await org.policy
        let after = await restored.policy
        XCTAssertEqual(after, before)
        let journalBefore = await org.journal
        let journalAfter = await restored.journal
        XCTAssertEqual(journalAfter, journalBefore)
        XCTAssertEqual(journalAfter.map(\.actionClass), [
            OrganizationActionClass.roleStatusPublish,
            OrganizationActionClass.ownerAdd, OrganizationActionClass.ownerAdd, OrganizationActionClass.ownerAdd,
            OrganizationActionClass.roleIssue, OrganizationActionClass.cellAdmit, OrganizationActionClass.cellRemove,
            OrganizationActionClass.ownerLeave,
        ])
        // The restarted vault remembers that Anne was taken out of the cell.
        await assertAccess(.admissionOlderThanRemoval) {
            try await restored.admitToCell(agreementData: agreementData, subject: try self.d(self.anne),
                cellUUID: cellUUID, domain: "private", bundle: unusedBundle, now: later.addingTimeInterval(5))
        }

        // A stored state that cannot account for a cell signature does not start.
        var stripped = wire
        stripped.cellAccess = nil
        let withoutRecords = stripped
        await assertVault(.snapshotRefused(.cellAccessDoesNotMatchJournal)) {
            try await OrganizationVault(restoring: withoutRecords, expectedSealHash: try seal.sealHash(),
                credentialType: self.credentialType, custodian: custodian)
        }
        // Nor one where the stored contract no longer carries the organization's signature
        // (every field the record is compared on is as it was; only the signed time moved).
        var swapped = wire
        var record = try XCTUnwrap(swapped.cellAccess?.first)
        var contract = try JSONDecoder().decode(Contract.self, from: record.document)
        contract.issuedAt += 1
        contract.expiresAt += 1
        record.document = try JSONEncoder().encode(contract)
        swapped.cellAccess?[0] = record
        let tampered = swapped
        await assertVault(.snapshotRefused(.cellAccessDoesNotMatchJournal)) {
            try await OrganizationVault(restoring: tampered, expectedSealHash: try seal.sealHash(),
                credentialType: self.credentialType, custodian: custodian)
        }
    }

    // MARK: Helpers

    private struct Outcome {
        var accepted: Bool
        var rule: String?
        var reason: String
    }

    private func person(_ letter: String) -> Identity {
        switch letter {
        case "K": return kari
        case "A": return anne
        case "B": return bjorn
        case "C": return cecilie
        case "D": return david
        default: return outsider
        }
    }

    private func role(of identity: Identity) -> OrganizationRole {
        identity.uuid == kari.uuid ? .inviter : .owner
    }

    /// Runs one contract case through the same code a vault and a chain
    /// verifier use: owner changes and amendments as real policy steps, the
    /// rest through the evaluator with the payload's role where there is one.
    private func decide(_ item: Case) async throws -> Outcome {
        let policy = try circle(item.owners.map(person))
        let approvers = item.approvers.map { (person($0), role(of: person($0))) }
        do {
            switch item.action {
            case OrganizationActionClass.ownerAdd, OrganizationActionClass.ownerRemove, OrganizationActionClass.ownerLeave:
                let next: GovernancePolicy
                if item.action == OrganizationActionClass.ownerAdd {
                    next = try policy.addingOwner(try d(newcomer), validFrom: iso(early))
                } else {
                    let leaving = item.subject.map(person) ?? person(item.owners.last ?? "X")
                    next = try policy.removingOwner(try d(leaving))
                }
                let step = try await ownerStep(from: policy, to: next, item.action, approvers: approvers)
                try GovernancePolicyChain.verify(step: step, replacing: policy, organizationAnchorID: anchorID)
                let used = try GovernancePolicyEvaluator.evaluate(policy: policy, bundle: step.bundle, now: t0)
                return Outcome(accepted: true, rule: used.ruleID, reason: "")
            case OrganizationActionClass.policyAmend:
                var next = policy
                next.version = policy.version + 1
                next.previousPolicyHash = try policy.policyHash()
                next.validFrom = iso(t0)
                let step = try await ownerStep(from: policy, to: next, item.action, approvers: approvers)
                try GovernancePolicyChain.verify(step: step, replacing: policy, organizationAnchorID: anchorID)
                return Outcome(accepted: true, rule: policy.amendmentRuleID, reason: "")
            default:
                let proposal = try self.proposal(under: policy, action: item.action, payload: Data(repeating: 7, count: 32),
                                                 roles: item.role.map { [$0] })
                let bundle = try await sign(proposal, approvers)
                let used = try GovernancePolicyEvaluator.evaluate(policy: policy, bundle: bundle, now: t0)
                return Outcome(accepted: true, rule: used.ruleID, reason: "")
            }
        } catch let error as GovernancePolicyChainError {
            return Outcome(accepted: false, rule: nil, reason: "\(error)")
        } catch let error as GovernanceEvaluationError {
            return Outcome(accepted: false, rule: nil, reason: "\(error)")
        }
    }

    private func circle(_ givers: [Identity]) throws -> GovernancePolicy {
        var policy = GovernancePolicy.giverCircle(policyID: anchorID, inviter: try d(kari), validFrom: iso(early))
        for giver in givers { policy = try policy.addingOwner(try d(giver), validFrom: iso(early)) }
        return policy
    }

    private func proposal(under policy: GovernancePolicy, action: String, payload: Data,
                          roles: [String]? = nil) throws -> OrganizationActionProposal {
        OrganizationActionProposal(
            organizationAnchorID: anchorID, policyHash: try policy.policyHash(), actionClass: action,
            payloadHash: payload, payloadSummary: "test", audience: anchorID,
            createdAt: iso(t0.addingTimeInterval(-60)), expiresAt: iso(t0.addingTimeInterval(3_600)),
            nonce: Data(UUID().uuidString.utf8), proposer: try d(kari), subjectRoles: roles)
    }

    private func sign(_ proposal: OrganizationActionProposal, _ approvers: [(Identity, OrganizationRole)]) async throws -> ApprovalBundle {
        var approvals: [OrganizationApproval] = []
        for (approver, role) in approvers {
            approvals.append(try await OrganizationApproval.signed(proposal: proposal, approver: approver, role: role, now: t0))
        }
        return ApprovalBundle(proposal: proposal, approvals: approvals)
    }

    private func ownerStep(from current: GovernancePolicy, to next: GovernancePolicy, _ action: String,
                           approvers: [(Identity, OrganizationRole)]) async throws -> GovernancePolicyAmendment {
        let proposal = try self.proposal(under: current, action: action, payload: try next.policyHash())
        return GovernancePolicyAmendment(policy: next, bundle: try await sign(proposal, approvers))
    }

    private func agreement(owner: Identity, subject: Identity, permission: String = "r---",
                           state: AgreementState = .signed, duration: Int = 600) throws -> Data {
        let agreement = Agreement(owner: owner)
        agreement.state = state
        agreement.signatories = [owner, subject.publicIdentitySnapshot()]
        agreement.conditions = []
        agreement.grants = [Grant(keypath: "name", permission: permission)]
        agreement.duration = duration
        return try JSONEncoder().encode(agreement)
    }

    private func makeSeal(policy: GovernancePolicy, founders: [Identity], founderRole: OrganizationRole?) throws -> OrganizationGenesisSeal {
        OrganizationGenesisSeal(anchorID: anchorID, displayName: "Giverne til Karis ønskeliste",
            initialPolicyHash: try policy.policyHash(), custodianKey: try d(custodianIdentity),
            founders: try founders.map(d), sealedAt: iso(t0), founderRole: founderRole)
    }

    private func genesis() async throws -> (OrganizationGenesisSeal, GovernancePolicy) {
        let policy = GovernancePolicy.giverCircle(policyID: anchorID, inviter: try d(kari), validFrom: iso(early))
        var seal = try makeSeal(policy: policy, founders: [kari], founderRole: .inviter)
        try await seal.sign(as: kari, now: t0)
        return (seal, policy)
    }

    private func makeCircle() async throws -> OrganizationVault {
        let (seal, policy) = try await genesis()
        return try await OrganizationVault(seal: seal, initialPolicy: policy,
            custodian: SoftwareOrganizationKeyCustodian(identity: custodianIdentity), credentialType: credentialType)
    }

    private func add(_ giver: Identity, to org: OrganizationVault, approvedBy approvers: [Identity]) async throws {
        let current = await org.policy
        try await change(org, to: try current.addingOwner(try d(giver), validFrom: iso(early)),
                         OrganizationActionClass.ownerAdd, approvedBy: approvers)
    }

    private func change(_ org: OrganizationVault, to next: GovernancePolicy, _ action: String,
                        approvedBy approvers: [Identity]) async throws {
        let proposal = try await org.proposeOwnerChange(next: next, actionClass: action, proposer: try d(kari), now: t0)
        try await org.changeOwners(to: next, bundle: try await approve(proposal, by: approvers), now: t0)
    }

    private func approve(_ proposal: OrganizationActionProposal, by approvers: [Identity]) async throws -> ApprovalBundle {
        var approvals: [OrganizationApproval] = []
        let at = ISO8601DateFormatter().date(from: proposal.createdAt) ?? t0
        for approver in approvers {
            approvals.append(try await OrganizationApproval.signed(proposal: proposal, approver: approver,
                                                                   role: role(of: approver), now: at))
        }
        return ApprovalBundle(proposal: proposal, approvals: approvals)
    }

    /// Random references: the vault's own counter starts at the same number
    /// in every vault, and the cell test runs beside a second, empty vault.
    private func identity(_ label: String) async throws -> Identity {
        var identity = Identity(UUID().uuidString, displayName: label, identityVault: vault)
        await vault.addIdentity(identity: &identity, for: label)
        return identity
    }

    private func d(_ identity: Identity) throws -> IdentityPublicKeyDescriptor {
        try IdentityLinkProtocolService.descriptor(for: identity)
    }

    private func iso(_ date: Date) -> String { IdentityLinkProtocolService.iso8601(date) }

    private func assertVault<T>(_ expected: OrganizationVaultError, file: StaticString = #filePath, line: UInt = #line,
                                _ body: () async throws -> T) async {
        do {
            _ = try await body()
            XCTFail("expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? OrganizationVaultError, expected, "\(error)", file: file, line: line)
        }
    }

    private func assertAccess<T>(_ expected: OrganizationCellAccessError, file: StaticString = #filePath, line: UInt = #line,
                                 _ body: () async throws -> T) async {
        do {
            _ = try await body()
            XCTFail("expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? OrganizationCellAccessError, expected, "\(error)", file: file, line: line)
        }
    }
}
