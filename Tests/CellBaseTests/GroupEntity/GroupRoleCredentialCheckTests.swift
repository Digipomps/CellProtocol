// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
import CellBaseTestSupport
@_spi(Testing) @_spi(CellRuntimeRecovery) @testable import CellBase

// The check a consumer makes right before an operation that needs a role of
// a group (the House adapter's points 1-4): the presented credential, the
// requester who presents it, the group and issuer the consumer trusts, the
// role and the credential type. Each way it can fail has its own decision.
//   valid, with the list's sequence           testAHolderPresentingTheirRoleIsValidOnTheListItNames
//   every reason                              testEachWayACredentialFailsHasItsOwnDecision
//   revoked between check and write           testARevocationBetweenTheCheckAndTheWriteIsCaughtByTheSecondCheck
//   no list lands inside performIfValid       testNoStatusListLandsBetweenTheDecisionAndTheWrite
//   inside an Agreement condition             testTheCheckAnswersAnAgreementConditionForTheContextsRequester
final class GroupRoleCredentialCheckTests: GroupHostStartTestCase {

    private struct Issued {
        var stage: GroupStage
        var holder: Identity
        var credentialID: String
        var credential: VCClaim
        var requirement: GroupRoleRequirement
    }

    private func issued(validUntil: String = GroupCredentialStatusCheckTests.farValidUntil) async throws -> Issued {
        let stage = try await startStage()
        let ada = try await identity("student:ada")
        let credentialID = try await issueRoleThroughTheGroup(stage, to: ada, validUntil: validUntil)
        let requirement = GroupRoleRequirement(
            anchor: stage.definition.anchor,
            issuerDID: try await issuerDID(of: stage),
            role: "student",
            credentialType: stage.definition.credentialType)
        return Issued(
            stage: stage, holder: ada, credentialID: credentialID,
            credential: try await credential(credentialID, of: stage, heldBy: ada),
            requirement: requirement)
    }

    private func revoke(_ issued: Issued) async throws {
        let revoke = try await createProposal(
            revokeRequest([issued.credentialID]), in: issued.stage.group, as: issued.stage.founder)
        let decided = try await decide(revoke, in: issued.stage.group, as: issued.stage.founder)
        XCTAssertEqual(decided[Proposal.status], .string("signed"))
    }

    /// A list of the group, signed by its custodian, that revokes `revoked`.
    private func signedList(_ issued: Issued, sequence: Int, revoked: [String]) async throws -> OrganizationRoleStatusList {
        var list = OrganizationRoleStatusList(
            organizationAnchorID: issued.requirement.anchor.id, issuerDID: issued.requirement.issuerDID,
            sequence: sequence, issuedAt: ISO8601DateFormatter().string(from: Date()),
            revokedCredentialIDs: revoked)
        list.signature = try await issued.stage.parties.custodian.sign(data: try list.canonicalPayloadData())
        return list
    }

    func testAHolderPresentingTheirRoleIsValidOnTheListItNames() async throws {
        let issued = try await issued()
        let status = await GroupCredentialStatusCheck.check(
            issued.credential, presentedBy: issued.holder, requirement: issued.requirement)
        XCTAssertEqual(status.decision, .valid)
        XCTAssertTrue(status.isValid)
        XCTAssertEqual(status.credentialID, issued.credentialID)
        XCTAssertNotNil(status.checkedAt)
        let mirrored = await CredentialStatusRegistry.shared.statusDetail(
            issuerDID: issued.requirement.issuerDID, credentialID: issued.credentialID)
        XCTAssertEqual(status.sequence, try XCTUnwrap(mirrored.sequence), "the answer names the list it decided on")
        XCTAssertNotNil(status.age)

        // The credential type is optional; the role is not.
        let anyType = GroupRoleRequirement(
            anchor: issued.requirement.anchor, issuerDID: issued.requirement.issuerDID, role: "student")
        let withoutType = await GroupCredentialStatusCheck.check(
            issued.credential, presentedBy: issued.holder, requirement: anyType)
        XCTAssertEqual(withoutType.decision, .valid)
        // By DID as well as by identity.
        let byDID = await GroupCredentialStatusCheck.check(
            issued.credential, presentedByDID: try issued.holder.did(), requirement: issued.requirement)
        XCTAssertEqual(byDID.decision, .valid)
    }

    func testEachWayACredentialFailsHasItsOwnDecision() async throws {
        // A role that ends a minute from now on the process clock.
        let ends = Date().addingTimeInterval(60)
        let issued = try await issued(validUntil: IdentityLinkProtocolService.iso8601(ends))
        let requirement = issued.requirement
        func check(
            _ credential: VCClaim? = nil, by requester: Identity? = nil,
            requiring requirement: GroupRoleRequirement? = nil, now: Date? = nil
        ) async -> GroupCredentialStatusDecision {
            await GroupCredentialStatusCheck.check(
                credential ?? issued.credential, presentedBy: requester ?? issued.holder,
                requirement: requirement ?? issued.requirement, now: now ?? Date()).decision
        }
        let valid = await check()
        XCTAssertEqual(valid, .valid)

        // Wrong subject: someone else presents Ada's credential, or someone
        // with no key at all.
        let grace = try await identity("student:grace")
        let presentedByGrace = await check(by: grace)
        XCTAssertEqual(presentedByGrace, .subjectMismatch)
        let presentedByNoKey = await check(by: Identity())
        XCTAssertEqual(presentedByNoKey, .subjectMismatch)
        let byNoDID = await GroupCredentialStatusCheck.check(
            issued.credential, presentedByDID: nil, requirement: requirement)
        XCTAssertEqual(byNoDID.decision, .subjectMismatch)

        // Wrong issuer and wrong anchor: the consumer trusts another group.
        let other = try await secondGroup()
        let otherDID = try IdentityLinkProtocolService.did(for: other.definition.custodianKey)
        let underOtherIssuer = await check(requiring: GroupRoleRequirement(
            anchor: requirement.anchor, issuerDID: otherDID, role: "student",
            credentialType: requirement.credentialType))
        XCTAssertEqual(underOtherIssuer, .issuerMismatch)
        let underOtherAnchor = await check(requiring: GroupRoleRequirement(
            anchor: other.definition.anchor, issuerDID: requirement.issuerDID, role: "student",
            credentialType: requirement.credentialType))
        XCTAssertEqual(underOtherAnchor, .anchorMismatch)

        // Another role, another credential type, not a role credential.
        let otherRole = await check(requiring: GroupRoleRequirement(
            anchor: requirement.anchor, issuerDID: requirement.issuerDID, role: "supervisor",
            credentialType: requirement.credentialType))
        XCTAssertEqual(otherRole, .roleMismatch)
        let otherType = await check(requiring: GroupRoleRequirement(
            anchor: requirement.anchor, issuerDID: requirement.issuerDID, role: "student",
            credentialType: other.definition.credentialType))
        XCTAssertEqual(otherType, .credentialTypeMismatch)
        var notARole = issued.credential
        notARole.type = notARole.type.filter { $0 != OrganizationRoleCredential.genericType }
        let notARoleDecision = await check(notARole)
        XCTAssertEqual(notARoleDecision, .notARoleCredential)
        // A role the holder changed after signing.
        var promoted = issued.credential
        promoted.credentialSubject[OrganizationRoleCredential.Field.role] = .string("supervisor")
        let promotedDecision = await check(promoted, requiring: GroupRoleRequirement(
            anchor: requirement.anchor, issuerDID: requirement.issuerDID, role: "supervisor"))
        XCTAssertEqual(promotedDecision, .issuerMismatch)

        // Expired: never revoked, the mirror fresh, and past validUntil.
        let expired = await check(now: ends.addingTimeInterval(60))
        XCTAssertEqual(expired, .expired)

        // Unknown: the mirror is too old, or holds nothing.
        let staleDecision = await GroupCredentialStatusCheck.check(
            issued.credential, presentedBy: issued.holder, requirement: requirement,
            now: Date().addingTimeInterval(30), maximumAge: 1)
        XCTAssertEqual(staleDecision.decision, .unknown)
        XCTAssertNotNil(staleDecision.sequence, "a stale answer still names the list it found")

        // Revoked.
        try await revoke(issued)
        let revoked = await check()
        XCTAssertEqual(revoked, .revoked)

        await CredentialStatusRegistry.shared.clear()
        let none = await check()
        XCTAssertEqual(none, .unknown)

        // The six reasons the House adapter tells apart are six decisions.
        XCTAssertEqual(
            Set([GroupCredentialStatusDecision.unknown, .expired, .revoked, .issuerMismatch, .anchorMismatch,
                 .subjectMismatch]).count, 6)
    }

    func testARevocationBetweenTheCheckAndTheWriteIsCaughtByTheSecondCheck() async throws {
        let issued = try await issued()
        var written: [String] = []
        // At admission, or at the start of the call: valid.
        let first = await GroupCredentialStatusCheck.check(
            issued.credential, presentedBy: issued.holder, requirement: issued.requirement)
        XCTAssertEqual(first.decision, .valid)

        // The call waits for something; meanwhile the group revokes the role
        // and the node's mirror takes the new list.
        try await revoke(issued)

        // Right before the write, as the last await: the revocation is seen.
        let second = await GroupCredentialStatusCheck.check(
            issued.credential, presentedBy: issued.holder, requirement: issued.requirement)
        if second.isValid {
            written.append("staff change")
        }
        XCTAssertEqual(second.decision, .revoked)
        XCTAssertGreaterThan(try XCTUnwrap(second.sequence), try XCTUnwrap(first.sequence))
        XCTAssertEqual(written, [], "the write went ahead on a revoked role")

        // The same through the fence: the write is not run.
        do {
            _ = try await GroupCredentialStatusCheck.performIfValid(
                issued.credential, presentedBy: issued.holder, requirement: issued.requirement
            ) { _ in
                XCTFail("the write ran on a revoked role")
                return true
            }
            XCTFail("performIfValid accepted a revoked role")
        } catch let notValid as GroupCredentialNotValid {
            XCTAssertEqual(notValid.decision, .revoked)
            XCTAssertEqual(notValid.status.sequence, second.sequence)
        }
    }

    func testNoStatusListLandsBetweenTheDecisionAndTheWrite() async throws {
        let issued = try await issued()
        // An error from the write is the caller's, unchanged.
        struct WriteFailed: Error {}
        do {
            _ = try await GroupCredentialStatusCheck.performIfValid(
                issued.credential, presentedBy: issued.holder, requirement: issued.requirement
            ) { _ -> Bool in throw WriteFailed() }
            XCTFail("the write's error was lost")
        } catch is WriteFailed {
        }

        let current = await GroupCredentialStatusCheck.check(
            issued.credential, presentedBy: issued.holder, requirement: issued.requirement)
        let revoking = try await signedList(
            issued, sequence: try XCTUnwrap(current.sequence) + 1, revoked: [issued.credentialID])
        let landed = LandedFlag()
        let arrival = TaskBox()

        let decided = try await GroupCredentialStatusCheck.performIfValid(
            issued.credential, presentedBy: issued.holder, requirement: issued.requirement
        ) { status -> Int in
            // A revoking list arrives while the write runs. It must wait
            // until the write is done.
            arrival.task = Task {
                try? await CredentialStatusRegistry.shared.accept(revoking)
                landed.set()
            }
            let until = Date().addingTimeInterval(0.3)
            while Date() < until {
                XCTAssertFalse(landed.isSet, "a status list landed inside the write")
                Thread.sleep(forTimeInterval: 0.01)
            }
            return try XCTUnwrap(status.sequence)
        }
        XCTAssertEqual(decided, current.sequence)
        await arrival.task?.value
        XCTAssertTrue(landed.isSet)
        let after = await GroupCredentialStatusCheck.check(
            issued.credential, presentedBy: issued.holder, requirement: issued.requirement)
        XCTAssertEqual(after.decision, .revoked, "the list landed after the write")
    }

    func testTheCheckAnswersAnAgreementConditionForTheContextsRequester() async throws {
        let issued = try await issued()
        let json = try JSONEncoder().encode(issued.credential)
        let presentations: [ValueType] = [
            .verifiableCredential(issued.credential),
            .data(json),
            try JSONDecoder().decode(ValueType.self, from: json),
        ]
        for presented in presentations {
            let status = await GroupCredentialStatusCheck.check(
                presented, in: ConnectContext(source: nil, target: nil, identity: issued.holder),
                requirement: issued.requirement)
            XCTAssertEqual(status.decision, .valid, "\(presented)")
            XCTAssertEqual(status.conditionState, .met)
        }
        let grace = try await identity("student:grace")
        let byAnother = await GroupCredentialStatusCheck.check(
            presentations[0], in: ConnectContext(source: nil, target: nil, identity: grace),
            requirement: issued.requirement)
        XCTAssertEqual(byAnother.decision, .subjectMismatch)
        XCTAssertEqual(byAnother.conditionState, .unresolved)
        let byNobody = await GroupCredentialStatusCheck.check(
            presentations[0], in: ConnectContext(source: nil, target: nil, identity: nil),
            requirement: issued.requirement)
        XCTAssertEqual(byNobody.decision, .subjectMismatch)
        let nothing = await GroupCredentialStatusCheck.check(
            .string("not a credential"), in: ConnectContext(source: nil, target: nil, identity: issued.holder),
            requirement: issued.requirement)
        XCTAssertEqual(nothing.decision, .notARoleCredential)
        XCTAssertEqual(nothing.conditionState, .unresolved)

        try await revoke(issued)
        let revoked = await GroupCredentialStatusCheck.check(
            presentations[0], in: ConnectContext(source: nil, target: nil, identity: issued.holder),
            requirement: issued.requirement)
        XCTAssertEqual(revoked.decision, .revoked)
        XCTAssertEqual(revoked.conditionState, .unresolved)
    }
}

private final class LandedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }
}

private final class TaskBox: @unchecked Sendable {
    var task: Task<Void, Never>?
}
