// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@testable import CellBase

/// Membership credentials signed by a group, the moderator role, the national-ID
/// pseudonym register and the Agreement condition that reads a membership.
/// PDD_medlemsbevis-gruppe_2026-11-24: test.cred.roundtrip and test.cred.tampered
/// (Swift column), test.mod.admit, test.mod.scope-negative, test.mod.self-negative,
/// test.nid.duplicate, test.nid.unlinkable, test.revoke.status,
/// test.revoke.free-pseudonym, test.priv.no-pseudonym-in-credential and
/// test.access.matrix (Swift column).
final class GroupMembershipTests: XCTestCase {
    private var vault: EphemeralIdentityVault!
    private var kjetil: Identity!
    private var moderator: Identity!
    private var student: Identity!
    private var outsider: Identity!
    private var custodianIdentity: Identity!
    private let anchorID = "entity:ifi-informasjonssystemer"
    private let credentialType = "InformasjonssystemerRoleCredential"
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() async throws {
        vault = EphemeralIdentityVault()
        kjetil = try await identity("kjetil")
        moderator = try await identity("moderator")
        student = try await identity("student")
        outsider = try await identity("outsider")
        custodianIdentity = try await identity("org-vault")
        await CredentialStatusRegistry.shared.clear()
    }

    override func tearDown() async throws {
        await CredentialStatusRegistry.shared.clear()
        CellBase.defaultCellResolver = nil
    }

    // MARK: Policy

    func testPolicyWithoutMembersIsUnchanged() throws {
        // A policy that does not admit members has exactly the rules it had
        // before membership existed, so existing groups keep their hash.
        let plain = try policy(moderators: [], admitsMembers: false)
        XCTAssertEqual(plain.rules.map(\.ruleID), [OwnershipAgreement.rolesRuleID, OwnershipAgreement.governanceRuleID])
        let admitting = try policy(moderators: [moderator])
        XCTAssertEqual(admitting.rules.map(\.ruleID),
                       [OwnershipAgreement.rolesRuleID, OwnershipAgreement.governanceRuleID, OwnershipAgreement.membershipRuleID])
        XCTAssertEqual(admitting.moderators.map(\.uuid), [try d(moderator).uuid])
        // An owner who is also moderator is one member with both roles.
        let both = try policy(moderators: [kjetil])
        XCTAssertEqual(both.members.count, 1)
        XCTAssertEqual(Set(both.members[0].roles), [TestRole.owner, TestRole.moderator])
    }

    // MARK: test.mod.admit, test.cred.roundtrip

    func testModeratorAdmitsMemberAndCredentialVerifies() async throws {
        let org = try await makeVault()
        let (proposal, unsigned) = try await org.proposeMembership(
            subject: try d(student), admittedVia: .moderator, validUntil: "2027-06-30", proposer: try d(student), now: t0)
        XCTAssertEqual(proposal.actionClass, OrganizationActionClass.membershipAdmit)
        // The summary says how the member was admitted, as a code; the
        // words are put in when it is shown.
        let summary = try XCTUnwrap(OrganizationSummary.decode(proposal.payloadSummary), proposal.payloadSummary)
        XCTAssertEqual(summary.text("admittedVia"), OrganizationRoleCredential.AdmissionRoute.moderator.rawValue)
        XCTAssertEqual(summary.text("role"), TestRole.member.rawValue)
        let signed = try await org.admitMember(credential: unsigned, bundle: try await approve(proposal, by: [(moderator, TestRole.moderator)]), now: t0)
        let verified = try await signed.verify()
        XCTAssertTrue(verified)
        XCTAssertEqual(signed.credentialSubject[OrganizationRoleCredential.Field.role], .string(TestRole.member.rawValue))
        XCTAssertEqual(signed.credentialSubject[OrganizationRoleCredential.Field.admittedVia], .string("moderator"))
        XCTAssertEqual(signed.credentialSubject["id"], .string(try student.did()))
        let entries = await org.journal
        XCTAssertEqual(entries.last?.ruleID, OwnershipAgreement.membershipRuleID)
        XCTAssertEqual(entries.last?.approverUUIDs, [try d(moderator).uuid])

        // An owner may admit too, by the roles quorum.
        let (p2, u2) = try await org.proposeMembership(
            subject: try d(outsider), admittedVia: .nationalIDNorway, validUntil: "2027-06-30", proposer: try d(kjetil), now: t0)
        let s2 = try await org.admitMember(credential: u2, bundle: try await approve(p2, by: [(kjetil, TestRole.owner)]), now: t0)
        XCTAssertEqual(s2.credentialSubject[OrganizationRoleCredential.Field.admittedVia], .string("national-id:NO"))
    }

    // MARK: test.mod.scope-negative

    func testModeratorCannotGiveAnyOtherRole() async throws {
        let org = try await makeVault()
        let (proposal, credential) = try await org.proposeRole(
            subject: try d(student), role: TestRole.researcher, cohort: "MasterHAVEN26", validUntil: "2027-06-30",
            proposer: try d(moderator), now: t0)
        await assertVault(.refused(.clauseNotSatisfied(ruleID: OwnershipAgreement.rolesRuleID))) {
            try await org.issueRole(credential: credential, bundle: try await self.approve(proposal, by: [(self.moderator, TestRole.moderator)]), now: self.t0)
        }
        // Nor change the policy.
        let next = try policy(moderators: [moderator, outsider], version: 2, previous: try await org.policy.policyHash())
        let amendment = try await org.proposeAmendment(next: next, proposer: try d(moderator), now: t0)
        await assertVault(.amendment(.approvalsRefused(.clauseNotSatisfied(ruleID: OwnershipAgreement.governanceRuleID)))) {
            try await org.amend(to: next, bundle: try await self.approve(amendment, by: [(self.moderator, TestRole.moderator)]), now: self.t0)
        }
        // A membership credential cannot be slipped through role.issue,
        // and role.issue cannot carry admittedVia.
        XCTAssertThrowsError(try OrganizationRoleCredential.unsigned(
            organizationAnchorID: anchorID, credentialType: credentialType, custodian: try d(custodianIdentity),
            subject: try d(student), role: TestRole.researcher, cohort: nil, validUntil: "2027-06-30",
            policyHash: Data(), issuedAt: t0, memberRoleID: TestRole.member.rawValue, admittedVia: .moderator))
        let (mp, mc) = try await org.proposeMembership(subject: try d(student), admittedVia: .moderator,
            validUntil: "2027-06-30", proposer: try d(kjetil), now: t0)
        await assertVault(.membershipNeedsMembershipAdmit) {
            try await org.issueRole(credential: mc, bundle: try await self.approve(mp, by: [(self.kjetil, TestRole.owner)]), now: self.t0)
        }
        // A moderator cannot revoke a role that is not a membership.
        let (rp, rc) = try await org.proposeRole(subject: try d(student), role: TestRole.researcher, cohort: nil,
            validUntil: "2027-06-30", proposer: try d(kjetil), now: t0)
        let researcher = try await org.issueRole(credential: rc, bundle: try await approve(rp, by: [(kjetil, TestRole.owner)]), now: t0)
        do {
            _ = try await org.proposeMembershipRevocation(credentialIDs: [researcher.id], proposer: try d(moderator), now: t0)
            XCTFail("membership revocation accepted a researcher credential")
        } catch {
            XCTAssertEqual(error as? OrganizationVaultError, .notAMembershipCredential(researcher.id))
        }
        let (revP, list) = try await org.proposeRevocation(credentialIDs: [researcher.id], proposer: try d(moderator), now: t0)
        await assertVault(.refused(.clauseNotSatisfied(ruleID: OwnershipAgreement.rolesRuleID))) {
            try await org.revoke(list: list, bundle: try await self.approve(revP, by: [(self.moderator, TestRole.moderator)]), now: self.t0)
        }
    }

    // MARK: test.mod.self-negative

    func testNobodyAdmitsThemselves() async throws {
        let org = try await makeVault()
        let (proposal, credential) = try await org.proposeMembership(
            subject: try d(moderator), admittedVia: .moderator, validUntil: "2027-06-30", proposer: try d(moderator), now: t0)
        await assertVault(.approverIsSubject) {
            try await org.admitMember(credential: credential, bundle: try await self.approve(proposal, by: [(self.moderator, TestRole.moderator)]), now: self.t0)
        }
        // Another moderator (here the owner) may.
        let signed = try await org.admitMember(credential: credential, bundle: try await approve(proposal, by: [(kjetil, TestRole.owner)]), now: t0)
        let verified = try await signed.verify()
        XCTAssertTrue(verified)
    }

    // MARK: test.cred.tampered

    func testChangedAdmissionRouteBreaksTheSignature() async throws {
        let org = try await makeVault()
        let (proposal, unsigned) = try await org.proposeMembership(
            subject: try d(student), admittedVia: .moderator, validUntil: "2027-06-30", proposer: try d(student), now: t0)
        var signed = try await org.admitMember(credential: unsigned, bundle: try await approve(proposal, by: [(moderator, TestRole.moderator)]), now: t0)
        signed.credentialSubject[OrganizationRoleCredential.Field.admittedVia] = .string("national-id:NO")
        let verified = try await signed.verify()
        XCTAssertFalse(verified)
    }

    // MARK: test.revoke.status, restore

    func testModeratorRevokesMembershipAndVaultRestores() async throws {
        let stored = SnapshotBox()
        let (seal, v1) = try await genesis()
        let org = try await OrganizationVault(seal: seal, initialPolicy: v1,
            custodian: SoftwareOrganizationKeyCustodian(identity: custodianIdentity), credentialType: credentialType,
            store: { stored.value = $0 })
        let (proposal, unsigned) = try await org.proposeMembership(
            subject: try d(student), admittedVia: .nationalIDNorway, validUntil: "2027-06-30", proposer: try d(student), now: t0)
        let signed = try await org.admitMember(credential: unsigned, bundle: try await approve(proposal, by: [(moderator, TestRole.moderator)]), now: t0)
        let (rp, list) = try await org.proposeMembershipRevocation(credentialIDs: [signed.id], proposer: try d(moderator), now: t0)
        XCTAssertEqual(rp.actionClass, OrganizationActionClass.membershipRevoke)
        let published = try await org.revokeMembership(list: list, bundle: try await approve(rp, by: [(moderator, TestRole.moderator)]), now: t0)
        try await CredentialStatusRegistry.shared.accept(published, now: t0)
        let status = await CredentialStatusRegistry.shared.status(issuerDID: try await org.issuerDID(), credentialID: signed.id, now: t0)
        XCTAssertEqual(status, .revoked)

        // The stored state restores, with both membership entries re-derived.
        let snapshot = try XCTUnwrap(stored.value)
        let restored = try await OrganizationVault(restoring: snapshot, expectedSealHash: try seal.sealHash(),
            credentialType: credentialType, custodian: SoftwareOrganizationKeyCustodian(identity: custodianIdentity))
        let restoredList = await restored.statusList
        XCTAssertEqual(restoredList?.revokedCredentialIDs, [signed.id])

        // A snapshot whose admission approval was swapped does not restore.
        var forged = snapshot
        let selfProposal = forged.bundles[0].proposal
        forged.bundles[0] = try await approve(selfProposal, by: [(student, TestRole.moderator)])
        do {
            _ = try await OrganizationVault(restoring: forged, expectedSealHash: try seal.sealHash(),
                credentialType: credentialType, custodian: SoftwareOrganizationKeyCustodian(identity: custodianIdentity))
            XCTFail("restored a snapshot with an unbacked admission")
        } catch {
            XCTAssertNotNil(error as? OrganizationVaultError)
        }
    }

    // MARK: test.priv.no-pseudonym-in-credential

    func testCredentialCarriesNoPseudonymOrNumber() async throws {
        let org = try await makeVault()
        let key = Data(repeating: 7, count: 32)
        let number = "01017012345"
        let pseudonym = try GroupNationalIDPseudonym.derive(key: key, groupAnchorID: anchorID, number: number)
        let (proposal, unsigned) = try await org.proposeMembership(
            subject: try d(student), admittedVia: .nationalIDNorway, validUntil: "2027-06-30", proposer: try d(student), now: t0)
        let signed = try await org.admitMember(credential: unsigned, bundle: try await approve(proposal, by: [(moderator, TestRole.moderator)]), now: t0)
        let text = String(decoding: try JSONEncoder().encode(signed), as: UTF8.self)
        XCTAssertFalse(text.contains(pseudonym))
        XCTAssertFalse(text.contains(number))
        XCTAssertEqual(Set(signed.credentialSubject.keys),
                       ["id", "organization", "role", "validUntil", "policyHash", "admittedVia"])
    }

    // MARK: test.nid.unlinkable

    func testPseudonymIsStablePerGroupAndUnlinkedAcrossGroups() throws {
        let keyA = Data(repeating: 1, count: 32)
        let keyB = Data(repeating: 2, count: 32)
        let a1 = try GroupNationalIDPseudonym.derive(key: keyA, groupAnchorID: "entity:a", number: "01017012345")
        let a2 = try GroupNationalIDPseudonym.derive(key: keyA, groupAnchorID: "entity:a", number: "010170 12345")
        let b = try GroupNationalIDPseudonym.derive(key: keyB, groupAnchorID: "entity:b", number: "01017012345")
        let sameKeyOtherGroup = try GroupNationalIDPseudonym.derive(key: keyA, groupAnchorID: "entity:b", number: "01017012345")
        XCTAssertEqual(a1, a2)
        XCTAssertNotEqual(a1, b)
        XCTAssertNotEqual(a1, sameKeyOtherGroup)
        XCTAssertEqual(a1.count, 64)
        XCTAssertThrowsError(try GroupNationalIDPseudonym.derive(key: keyA, groupAnchorID: "entity:a", number: "0101701234")) {
            XCTAssertEqual($0 as? GroupNationalIDError, .malformedNumber)
        }
        XCTAssertThrowsError(try GroupNationalIDPseudonym.derive(key: Data(repeating: 1, count: 16), groupAnchorID: "entity:a", number: "01017012345")) {
            XCTAssertEqual($0 as? GroupNationalIDError, .keyTooShort)
        }
    }

    private struct PseudonymVectors: Decodable {
        struct Vector: Decodable { let id: String; let keyHex: String; let groupAnchorID: String; let number: String; let pseudonym: String }
        let vectors: [Vector]
    }

    /// fixtures/interop/v1/org.membership.pseudonym-vectors.json was computed by
    /// an independent implementation (Python hmac); Swift must match it byte for byte.
    func testPseudonymMatchesSharedVectors() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("fixtures/interop/v1/org.membership.pseudonym-vectors.json")
        let file = try JSONDecoder().decode(PseudonymVectors.self, from: Data(contentsOf: url))
        XCTAssertEqual(file.vectors.count, 6)
        for vector in file.vectors {
            var key = Data()
            var hex = Substring(vector.keyHex)
            while hex.isEmpty == false { key.append(UInt8(hex.prefix(2), radix: 16)!); hex = hex.dropFirst(2) }
            XCTAssertEqual(try GroupNationalIDPseudonym.derive(key: key, groupAnchorID: vector.groupAnchorID, number: vector.number),
                           vector.pseudonym, vector.id)
        }
    }

    // MARK: test.nid.duplicate, test.revoke.free-pseudonym

    func testOneMembershipPerNumberMoveAndLeave() throws {
        var register = GroupMembershipRegister()
        let p = try GroupNationalIDPseudonym.derive(key: Data(repeating: 9, count: 32), groupAnchorID: anchorID, number: "01017012345")
        let first = try register.admitByNationalID(pseudonym: p, subjectUUID: "phone-1", credentialID: "cred-1",
                                                   consentedAt: "2026-11-30T10:00:00Z", admittedAt: "2026-11-30T10:00:05Z")
        XCTAssertThrowsError(try register.admitByNationalID(pseudonym: p, subjectUUID: "phone-2", credentialID: "cred-2",
                                                            consentedAt: "2026-11-30T11:00:00Z", admittedAt: "2026-11-30T11:00:05Z")) {
            XCTAssertEqual($0 as? GroupMembershipRegisterError, .numberAlreadyMember(membershipID: first.membershipID))
        }
        // Moving keeps the membership id, so a vote per membership is not counted twice.
        let moved = try register.move(pseudonym: p, toSubject: "phone-2", newCredentialID: "cred-2",
                                      consentedAt: "2026-11-30T11:00:00Z", movedAt: "2026-11-30T11:00:05Z")
        XCTAssertEqual(moved.revokedCredentialID, "cred-1")
        XCTAssertEqual(moved.previousSubjectUUID, "phone-1")
        XCTAssertEqual(moved.entry.membershipID, first.membershipID)
        XCTAssertEqual(register.entries.count, 1)

        // A moderator-admitted identity is one more membership; nothing links it to the number.
        _ = try register.admitByModerator(subjectUUID: "laptop", credentialID: "cred-3", admittedAt: "2026-11-30T12:00:00Z")
        XCTAssertEqual(register.entries.count, 2)

        // Leaving deletes the pseudonym; the same number can come back.
        let left = try register.leave(membershipID: first.membershipID)
        XCTAssertEqual(left.credentialID, "cred-2")
        XCTAssertNil(register.entry(forPseudonym: p))
        let encoded = String(decoding: try JSONEncoder().encode(register), as: UTF8.self)
        XCTAssertFalse(encoded.contains(p))
        _ = try register.admitByNationalID(pseudonym: p, subjectUUID: "phone-3", credentialID: "cred-4",
                                           consentedAt: "2026-12-01T10:00:00Z", admittedAt: "2026-12-01T10:00:05Z")
    }

    // MARK: test.access.matrix (Swift column)

    private struct AccessScenario: Decodable {
        let id: String
        let admittedVia: String
        let tamper: Bool
        let issuerTrusted: Bool
        let status: String
        let requirement: String
        let decision: String
        let reason: String
    }

    private struct AccessMatrix: Decodable {
        let scenarios: [AccessScenario]
    }

    /// fixtures/interop/v1/org.membership.access-matrix.json. «member» asks for
    /// role == member; «national-id» asks for admittedVia == national-id:NO,
    /// which only a membership credential can carry.
    func testMembershipAccessMatrixMatchesSharedTable() async throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("fixtures/interop/v1/org.membership.access-matrix.json")
        let matrix = try JSONDecoder().decode(AccessMatrix.self, from: Data(contentsOf: url))
        XCTAssertEqual(matrix.scenarios.count, 8)
        for scenario in matrix.scenarios {
            await CredentialStatusRegistry.shared.clear()
            let org = try await makeVault()
            let issuerDID = try await org.issuerDID()
            let via = try XCTUnwrap(OrganizationRoleCredential.AdmissionRoute(rawValue: scenario.admittedVia))
            let (proposal, unsigned) = try await org.proposeMembership(subject: try d(student), admittedVia: via,
                validUntil: "2099-06-30", proposer: try d(student), now: Date())
            var credential = try await org.admitMember(credential: unsigned, bundle: try await approve(proposal, by: [(moderator, TestRole.moderator)]), now: Date())
            if scenario.tamper {
                credential.credentialSubject[OrganizationRoleCredential.Field.admittedVia] = .string("national-id:NO")
            }
            let firstListOptional = await org.statusList
            let firstList = try XCTUnwrap(firstListOptional)
            switch scenario.status {
            case "fresh":
                try await CredentialStatusRegistry.shared.accept(firstList)
            case "stale":
                try await CredentialStatusRegistry.shared.accept(firstList, now: Date().addingTimeInterval(-601))
            case "revoked":
                let (rp, list) = try await org.proposeMembershipRevocation(credentialIDs: [credential.id], proposer: try d(moderator), now: Date())
                try await CredentialStatusRegistry.shared.accept(try await org.revokeMembership(list: list, bundle: try await approve(rp, by: [(moderator, TestRole.moderator)]), now: Date()))
            default:
                XCTFail("\(scenario.id): unknown status \(scenario.status)")
            }
            let (path, expected) = scenario.requirement == "national-id"
                ? (OrganizationRoleCredential.Field.admittedVia, "national-id:NO")
                : (OrganizationRoleCredential.Field.role, TestRole.member.rawValue)
            let rig = try await conditionRig(issuerDID: issuerDID, credential: credential, registerIssuer: scenario.issuerTrusted,
                                             subjectPath: path, expectedValue: expected)
            let state = await rig.condition.isMet(context: ConnectContext(source: nil, target: rig.target, identity: student))
            XCTAssertEqual(state == .met ? "met" : "unresolved", scenario.decision, scenario.id)

            let resolved = try await CellBase.defaultCellResolver?.cellAtEndpoint(endpoint: "cell:///TrustedIssuers", requester: student)
            let trusted = try XCTUnwrap(resolved as? Meddle)
            let response = try await trusted.set(keypath: "trustedIssuers.evaluate", value: .object([
                "issuerId": .string(issuerDID), "contextId": .string(rig.contextID),
                "requesterId": .string(try student.did()),
                "candidateVc": .object(try JSONDecoder().decode(Object.self, from: try JSONEncoder().encode(credential))),
            ]), requester: student)
            guard case .object(let body)? = response, case .list(let reasons)? = body["reasons"] else {
                XCTFail("\(scenario.id): no reasons in \(String(describing: response))")
                continue
            }
            XCTAssertTrue(reasons.contains(.string(scenario.reason)), "\(scenario.id): \(reasons) lacks \(scenario.reason)")
        }
    }

    // MARK: Helpers

    private final class SnapshotBox: @unchecked Sendable {
        var value: OrganizationVaultSnapshot?
    }

    private struct ConditionRig {
        let target: GeneralCell
        let condition: ProvedClaimCondition
        let contextID: String
    }

    private func conditionRig(issuerDID: String, credential: VCClaim, registerIssuer: Bool,
                              subjectPath: String, expectedValue: String) async throws -> ConditionRig {
        CellBase.debugValidateAccessForEverything = false
        let resolver = MockCellResolver()
        CellBase.defaultCellResolver = resolver
        let registryOwner = try await identity("node-owner")
        let targetOwner = try await identity("target-owner")
        let contextID = "informasjonssystemer.member"

        let anchor = TestEmitCell(owner: student, uuid: "student-anchor-\(UUID().uuidString)")
        _ = try await anchor.set(keypath: "claims.informasjonssystemer_member",
                                 value: .verifiableCredential(credential), requester: student)
        try await resolver.registerNamedEmitCell(name: "EntityAnchor", emitCell: anchor, scope: .identityUnique, identity: student)

        let trusted = await TrustedIssuerCell(owner: registryOwner)
        try await resolver.registerNamedEmitCell(name: "TrustedIssuers", emitCell: trusted, scope: .scaffoldUnique, identity: student)
        _ = try await trusted.set(keypath: "trustedIssuers.policy.upsert", value: .object([
            "contextId": .string(contextID),
            "threshold": .float(0.5),
            "maximumCredentialAgeSeconds": .float(400.0 * 86_400.0),
            "requireRevocationCheck": .bool(true),
            "requireSubjectBinding": .bool(true),
            "requireIndependentSources": .integer(0),
            "acceptedDidMethods": .list([.string("did:key")]),
            "claimSchema": .object([
                "credentialType": .string(credentialType),
                "subjectPath": .string("credentialSubject.\(subjectPath)"),
                "operator": .string("=="),
                "expectedValue": .string(expectedValue),
            ]),
        ]), requester: registryOwner)
        if registerIssuer {
            _ = try await trusted.set(keypath: "trustedIssuers.issuer.upsert", value: .object([
                "issuerId": .string(issuerDID),
                "displayName": .string("Informasjonssystemer (Ifi, UiO)"),
                "issuerKind": .string("institution"),
                "baseWeight": .float(0.9),
                "contexts": .list([.string(contextID)]),
            ]), requester: registryOwner)
        }
        let target = await GeneralCell(owner: targetOwner)
        let condition = ProvedClaimCondition(
            name: contextID,
            statement: "identity.claims.informasjonssystemer_member = \"\(expectedValue)\"",
            requiredCredentialType: credentialType,
            subjectClaimPath: subjectPath)
        return ConditionRig(target: target, condition: condition, contextID: contextID)
    }

    private func identity(_ context: String) async throws -> Identity {
        guard let identity = await vault.identity(for: context, makeNewIfNotFound: true) else {
            throw IdentityVaultError.noVaultIdentity
        }
        return identity
    }

    private func d(_ identity: Identity) throws -> IdentityPublicKeyDescriptor {
        try IdentityLinkProtocolService.descriptor(for: identity)
    }

    private func iso(_ date: Date) -> String { IdentityLinkProtocolService.iso8601(date) }

    private func policy(moderators: [Identity], admitsMembers: Bool = true, version: Int = 1, previous: Data? = nil) throws -> GovernancePolicy {
        try GovernancePolicy.ownerGroup(policyID: anchorID, version: version, previousPolicyHash: previous,
            owners: [try d(kjetil)], agreement: .rolesOneGovernanceAll,
            ownerRoleID: TestRole.owner, moderatorRoleID: TestRole.moderator, memberRoleID: TestRole.member,
            validFrom: iso(Date(timeIntervalSince1970: 1_700_000_000)),
            moderators: try moderators.map(d), admitsMembers: admitsMembers)
    }

    private func genesis() async throws -> (OrganizationGenesisSeal, GovernancePolicy) {
        let v1 = try policy(moderators: [moderator])
        var seal = OrganizationGenesisSeal(anchorID: anchorID, displayName: "Informasjonssystemer (Ifi, UiO)",
            initialPolicyHash: try v1.policyHash(), custodianKey: try d(custodianIdentity),
            founders: [try d(kjetil)], sealedAt: iso(t0))
        try await seal.sign(as: kjetil, now: t0)
        return (seal, v1)
    }

    private func makeVault() async throws -> OrganizationVault {
        let (seal, v1) = try await genesis()
        return try await OrganizationVault(seal: seal, initialPolicy: v1,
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
}
