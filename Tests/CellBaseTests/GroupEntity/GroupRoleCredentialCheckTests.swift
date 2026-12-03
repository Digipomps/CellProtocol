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
//   the condition an Agreement carries        testAGroupRoleConditionInAnAgreementIsMetOnlyByAValidRoleOfTheGroup
//   only where the node owner lists the group testAGroupRoleConditionIsMetOnlyWhileTheNodeOwnerListsTheGroupForItsContext
//   only the node owner's TrustedIssuers      testAGroupRoleConditionReliesOnlyOnATrustedIssuersTheNodeOwnerOwns
//   the write re-check sees a delisting       testAWriteOnTheConditionIsRefusedOnceTheNodeOwnerDelistsTheGroup
//   a condition it cannot check, and its JSON testAGroupRoleConditionThatCannotBeCheckedIsNoAuthorization
//   an actor writes its own state in the fence testAnActorWritesItsOwnStateInsideTheFence
final class GroupRoleCredentialCheckTests: GroupDirectoryTestCase {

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
            role: TestRole.student,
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

    /// A consumer cell the node's resolver hosts, so a `GroupRoleCondition`
    /// on it reaches the node's TrustedIssuers.
    private func hostedConsumer(_ name: String = "Consumer") async throws -> GeneralCell {
        let owner = try await identity("consumer:owner")
        let consumer = await GeneralCell(owner: owner)
        try await resolver.registerNamedEmitCell(name: name, emitCell: consumer, scope: .scaffoldUnique, identity: owner)
        XCTAssertTrue(consumer.owningResolver === resolver)
        return consumer
    }

    /// Makes `CellBase.defaultCellResolver` a resolver where each holder's
    /// identity holds `credential` at `claims.<path>`, as an identity's own
    /// entity anchor would. The previous resolver is put back after the
    /// test.
    private func presentAt(_ path: String, _ holders: [(Identity, VCClaim)]) async throws {
        let previousResolver = CellBase.defaultCellResolver
        addTeardownBlock { CellBase.defaultCellResolver = previousResolver }
        let identities = MockCellResolver()
        CellBase.defaultCellResolver = identities
        for (holder, credential) in holders {
            let anchor = TestEmitCell(owner: holder, uuid: "entity-anchor-\(UUID().uuidString)")
            _ = try await anchor.set(
                keypath: "claims.\(path)", value: .verifiableCredential(credential), requester: holder)
            try await identities.registerNamedEmitCell(
                name: "EntityAnchor", emitCell: anchor, scope: .identityUnique, identity: holder)
        }
    }

    /// The node owner lists the issued group for `context`, for the role
    /// `student`.
    private func listGroup(_ issued: Issued, for context: String) async throws {
        let listed = try await directorySet(GroupDirectoryContract.trustList, [
            DirectoryField.anchorID: .string(issued.requirement.anchor.id),
            DirectoryField.contextID: .string(context),
            DirectoryField.claimPath: .string("credentialSubject.role"),
            DirectoryField.expectedValue: .string(TestRole.student),
        ], as: nodeOwner)
        XCTAssertEqual(listed[DirectoryField.issuerDID], .string(issued.requirement.issuerDID))
    }

    /// A list of the group, signed by its custodian, that revokes `revoked`.
    private func signedList(
        _ issued: Issued, anchorID: String? = nil, sequence: Int, revoked: [String]
    ) async throws -> OrganizationRoleStatusList {
        var list = OrganizationRoleStatusList(
            organizationAnchorID: anchorID ?? issued.requirement.anchor.id, issuerDID: issued.requirement.issuerDID,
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
            anchor: issued.requirement.anchor, issuerDID: issued.requirement.issuerDID, role: TestRole.student)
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
            anchor: requirement.anchor, issuerDID: otherDID, role: TestRole.student,
            credentialType: requirement.credentialType))
        XCTAssertEqual(underOtherIssuer, .issuerMismatch)
        let underOtherAnchor = await check(requiring: GroupRoleRequirement(
            anchor: other.definition.anchor, issuerDID: requirement.issuerDID, role: TestRole.student,
            credentialType: requirement.credentialType))
        XCTAssertEqual(underOtherAnchor, .anchorMismatch)

        // Another role, another credential type, not a role credential.
        let otherRole = await check(requiring: GroupRoleRequirement(
            anchor: requirement.anchor, issuerDID: requirement.issuerDID, role: TestRole.supervisor,
            credentialType: requirement.credentialType))
        XCTAssertEqual(otherRole, .roleMismatch)
        let otherType = await check(requiring: GroupRoleRequirement(
            anchor: requirement.anchor, issuerDID: requirement.issuerDID, role: TestRole.student,
            credentialType: other.definition.credentialType))
        XCTAssertEqual(otherType, .credentialTypeMismatch)
        var notARole = issued.credential
        notARole.type = notARole.type.filter { $0 != OrganizationRoleCredential.genericType }
        let notARoleDecision = await check(notARole)
        XCTAssertEqual(notARoleDecision, .notARoleCredential)
        // A role the holder changed after signing.
        var promoted = issued.credential
        promoted.credentialSubject[OrganizationRoleCredential.Field.role] = .string(TestRole.supervisor)
        let promotedDecision = await check(promoted, requiring: GroupRoleRequirement(
            anchor: requirement.anchor, issuerDID: requirement.issuerDID, role: TestRole.supervisor))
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
        let revokedStatus = await GroupCredentialStatusCheck.check(
            issued.credential, presentedBy: issued.holder, requirement: requirement)
        XCTAssertEqual(revokedStatus.decision, .revoked)

        // The trusted issuer's own key, signing a list for another anchor:
        // the mirrored list is not this group's, whatever the credential
        // says.
        let foreignList = try await signedList(
            issued, anchorID: other.definition.anchor.id,
            sequence: try XCTUnwrap(revokedStatus.sequence) + 1, revoked: [])
        try await CredentialStatusRegistry.shared.accept(foreignList)
        let onAForeignList = await check()
        XCTAssertEqual(onAForeignList, .anchorMismatch)

        await CredentialStatusRegistry.shared.clear()
        let none = await check()
        XCTAssertEqual(none, .unknown)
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

    func testAGroupRoleConditionInAnAgreementIsMetOnlyByAValidRoleOfTheGroup() async throws {
        let issued = try await issued()
        let requirement = issued.requirement
        let keypath = "identity.claims.group_student"
        let condition = GroupRoleCondition(
            name: "consumer.student", anchor: requirement.anchor, issuerDID: requirement.issuerDID,
            role: TestRole.student, credentialType: requirement.credentialType, credentialKeypath: keypath,
            trustContextID: "consumer.student")
        XCTAssertEqual(condition.requirement, requirement)
        XCTAssertNil(condition.fault)

        // An Agreement carries it, and it comes back from the Agreement's
        // JSON as itself.
        let consumer = try await hostedConsumer()
        let template = Agreement(owner: consumer.storedOwnerIdentity)
        template.conditions = []
        try template.addCondition(condition)
        let decoded = try JSONDecoder().decode(Agreement.self, from: try JSONEncoder().encode(template))
        XCTAssertEqual(decoded.conditions.count, 1)
        XCTAssertEqual(decoded.conditions.first as? GroupRoleCondition, condition)

        // A template admits automatically on it, but not on one that names
        // no group it can check.
        XCTAssertTrue(consumer.isAuthorizationEnforcingCondition(condition))
        var noAnchor = condition
        noAnchor.organizationAnchorID = "not-an-anchor"
        XCTAssertFalse(consumer.isAuthorizationEnforcingCondition(noAnchor))
        var notTheRequesters = condition
        notTheRequesters.credentialKeypath = "target.claims.group_student"
        XCTAssertFalse(consumer.isAuthorizationEnforcingCondition(notTheRequesters))
        var noContext = condition
        noContext.trustContextID = " "
        XCTAssertFalse(consumer.isAuthorizationEnforcingCondition(noContext))

        // The node owner lists the group for the condition's context.
        try await registerTrustedIssuers()
        try await listGroup(issued, for: "consumer.student")

        // The credential is read from the requester's own identity.
        let grace = try await identity("student:grace")
        try await presentAt("group_student", [(issued.holder, issued.credential), (grace, issued.credential)])
        func state(_ condition: GroupRoleCondition, for requester: Identity?) async -> ConditionState {
            await condition.isMet(context: ConnectContext(source: nil, target: consumer, identity: requester))
        }
        let byHolder = await state(condition, for: issued.holder)
        XCTAssertEqual(byHolder, .met)
        let reason = await condition.status(
            context: ConnectContext(source: nil, target: consumer, identity: issued.holder))
        XCTAssertEqual(reason.decision, .valid)

        // Ada's credential in Grace's identity is not Grace's role.
        let byGrace = await state(condition, for: grace)
        XCTAssertEqual(byGrace, .unresolved)
        let graceReason = await condition.status(context: ConnectContext(source: nil, target: consumer, identity: grace))
        XCTAssertEqual(graceReason.decision, .subjectMismatch)
        let byNobody = await state(condition, for: nil)
        XCTAssertEqual(byNobody, .unresolved)
        // Another role, an anchor that is no anchor, a keypath that is not
        // the requester's own, no trust context.
        var supervisor = condition
        supervisor.role = TestRole.supervisor
        let asSupervisor = await state(supervisor, for: issued.holder)
        XCTAssertEqual(asSupervisor, .unresolved)
        for (what, faulty) in [("no anchor", noAnchor), ("not the requester's", notTheRequesters), ("no context", noContext)] {
            let faultyState = await state(faulty, for: issued.holder)
            XCTAssertEqual(faultyState, .unresolved, what)
        }

        // The list the node mirrors for the issuer must be this group's:
        // ProvedClaimCondition does not look at that, this condition does.
        let current = await GroupCredentialStatusCheck.check(
            issued.credential, presentedBy: issued.holder, requirement: requirement)
        let other = try await secondGroup()
        try await CredentialStatusRegistry.shared.accept(try await signedList(
            issued, anchorID: other.definition.anchor.id, sequence: try XCTUnwrap(current.sequence) + 1, revoked: []))
        let onAForeignList = await condition.status(
            context: ConnectContext(source: nil, target: consumer, identity: issued.holder))
        XCTAssertEqual(onAForeignList.decision, .anchorMismatch)
        XCTAssertEqual(onAForeignList.conditionState, .unresolved)

        // Revoked: no longer met.
        try await CredentialStatusRegistry.shared.accept(try await signedList(
            issued, sequence: try XCTUnwrap(current.sequence) + 2, revoked: [issued.credentialID]))
        let afterRevocation = await state(condition, for: issued.holder)
        XCTAssertEqual(afterRevocation, .unresolved)
    }

    /// The condition is bound to the node owner's trust: a group the
    /// consumer names is relied on only while the node owner lists its
    /// issuer for the condition's context with `trust.list`. Without
    /// TrustedIssuers, unlisted, listed for another context, and delisted
    /// it is refused; the group check alone passes all along.
    func testAGroupRoleConditionIsMetOnlyWhileTheNodeOwnerListsTheGroupForItsContext() async throws {
        let issued = try await issued()
        let requirement = issued.requirement
        let condition = GroupRoleCondition(
            name: "house.students", anchor: requirement.anchor, issuerDID: requirement.issuerDID,
            role: TestRole.student, credentialType: requirement.credentialType,
            credentialKeypath: "identity.claims.house_student", trustContextID: "house.students")
        let consumer = try await hostedConsumer()
        try await presentAt("house_student", [(issued.holder, issued.credential)])
        func decision(on target: GeneralCell? = nil) async -> GroupCredentialStatusDecision {
            await condition.status(
                context: ConnectContext(source: nil, target: target ?? consumer, identity: issued.holder)).decision
        }
        func met() async -> ConditionState {
            await condition.isMet(context: ConnectContext(source: nil, target: consumer, identity: issued.holder))
        }
        let groupCheck = await GroupCredentialStatusCheck.check(
            issued.credential, presentedBy: issued.holder, requirement: requirement)
        XCTAssertEqual(groupCheck.decision, .valid, "the premise: the role itself is good")

        // No TrustedIssuers on the node: closed.
        let withoutIssuers = await decision()
        XCTAssertEqual(withoutIssuers, .notTrustedByNode)
        let closed = await met()
        XCTAssertEqual(closed, .unresolved)

        // TrustedIssuers, and the group not listed.
        let trusted = try await registerTrustedIssuers()
        let unlisted = await decision()
        XCTAssertEqual(unlisted, .notTrustedByNode, "a group the node owner never listed")

        // Listed, for another context only.
        try await listGroup(issued, for: "library.students")
        let elsewhere = await decision()
        XCTAssertEqual(elsewhere, .notTrustedByNode, "a listing for another context counted here")

        // Listed for this context.
        try await listGroup(issued, for: "house.students")
        let listed = await decision()
        XCTAssertEqual(listed, .valid)
        let open = await met()
        XCTAssertEqual(open, .met)

        // A target no resolver hosts has no node whose owner lists anything.
        let unhosted = await GeneralCell(owner: try await identity("consumer:unhosted"))
        let nowhere = await decision(on: unhosted)
        XCTAssertEqual(nowhere, .notTrustedByNode)

        // Delisted from this context, still listed for the other.
        _ = try await trusted.set(keypath: "trustedIssuers.issuer.upsert", value: .object([
            "issuerId": .string(requirement.issuerDID), "displayName": .string("Delisted here"),
            "issuerKind": .string("organization"), "baseWeight": .float(1.0),
            "contexts": .list([.string("library.students")]), "status": .string("active"),
        ]), requester: nodeOwner)
        let delisted = await decision()
        XCTAssertEqual(delisted, .notTrustedByNode, "a delisting did not take effect")
        let closedAgain = await met()
        XCTAssertEqual(closedAgain, .unresolved)
    }

    /// Only the node owner's TrustedIssuers counts. One that another
    /// identity owns at `cell:///TrustedIssuers` (here the consumer's own
    /// owner), configured with the very policy `trust.list` writes and with
    /// the group's issuer in the condition's context, trusts the group when
    /// asked directly, and the condition still refuses: the node owner has
    /// listed nothing, and `trust.list` cannot list there.
    func testAGroupRoleConditionReliesOnlyOnATrustedIssuersTheNodeOwnerOwns() async throws {
        let issued = try await issued()
        let requirement = issued.requirement
        let context = "house.students"
        let condition = GroupRoleCondition(
            name: "house.students", anchor: requirement.anchor, issuerDID: requirement.issuerDID,
            role: TestRole.student, credentialType: requirement.credentialType,
            credentialKeypath: "identity.claims.house_student", trustContextID: context)
        let consumer = try await hostedConsumer()
        try await presentAt("house_student", [(issued.holder, issued.credential)])

        let other = try await identity("consumer:owner")
        let foreign = try await registerTrustedIssuers(owner: other)
        let policy = GroupEntityHost.trustPolicy(
            GroupTrustContext(contextID: context, claimPath: "credentialSubject.role", expectedValue: TestRole.student),
            credentialType: issued.stage.definition.credentialType)
        _ = try await foreign.set(keypath: "trustedIssuers.policy.upsert", value: .object(policy), requester: other)
        _ = try await foreign.set(keypath: "trustedIssuers.issuer.upsert", value: .object([
            "issuerId": .string(requirement.issuerDID), "displayName": .string("Listed by the consumer"),
            "issuerKind": .string("organization"), "baseWeight": .float(1.0),
            "contexts": .list([.string(context)]), "status": .string("active"),
        ]), requester: other)

        // The premise: that TrustedIssuers trusts the group for the context.
        let candidate = try JSONDecoder().decode(Object.self, from: try JSONEncoder().encode(issued.credential))
        let answer = try await foreign.set(keypath: "trustedIssuers.evaluate", value: .object([
            "issuerId": .string(requirement.issuerDID), "contextId": .string(context),
            "requesterId": .string(try issued.holder.did()), "candidateVc": .object(candidate),
        ]), requester: issued.holder)
        guard case .object(let body)? = answer else { return XCTFail("no evaluation") }
        XCTAssertEqual(body["decision"], .string("trusted"), "the premise: the consumer's own configuration trusts the group")

        // The node owner cannot list there.
        do {
            _ = try await directorySet(GroupDirectoryContract.trustList, [
                DirectoryField.anchorID: .string(requirement.anchor.id),
                DirectoryField.contextID: .string(context),
                DirectoryField.claimPath: .string("credentialSubject.role"),
                DirectoryField.expectedValue: .string(TestRole.student),
            ], as: nodeOwner)
            XCTFail("trust.list wrote to a TrustedIssuers the node owner does not own")
        } catch {}

        let status = await condition.status(
            context: ConnectContext(source: nil, target: consumer, identity: issued.holder))
        XCTAssertEqual(status.decision, .notTrustedByNode, "trusted on a TrustedIssuers the node owner does not own")
        let met = await condition.isMet(
            context: ConnectContext(source: nil, target: consumer, identity: issued.holder))
        XCTAssertEqual(met, .unresolved)
        var wrote = false
        do {
            try await condition.performIfValid(issued.credential, presentedBy: issued.holder, at: consumer) { _ in
                wrote = true
            }
            XCTFail("a write ran on a TrustedIssuers the node owner does not own")
        } catch let refusal as GroupCredentialNotValid {
            XCTAssertEqual(refusal.decision, .notTrustedByNode)
        }
        XCTAssertFalse(wrote)
    }

    /// An admission lasts as long as the contract runs; the write on it
    /// re-checks with the condition's `performIfValid`. Once the node owner
    /// delists the group for the condition's context, that re-check refuses
    /// with `notTrustedByNode` and the write does not run, though the
    /// group's own check (`GroupCredentialStatusCheck.performIfValid`) still
    /// passes: the role is neither revoked nor stale. A revocation is
    /// refused there too, and a condition with a fault never writes.
    func testAWriteOnTheConditionIsRefusedOnceTheNodeOwnerDelistsTheGroup() async throws {
        let issued = try await issued()
        let requirement = issued.requirement
        let context = "house.students"
        let condition = GroupRoleCondition(
            name: "house.students", anchor: requirement.anchor, issuerDID: requirement.issuerDID,
            role: TestRole.student, credentialType: requirement.credentialType,
            credentialKeypath: "identity.claims.house_student", trustContextID: context)
        let consumer = try await hostedConsumer()
        try await presentAt("house_student", [(issued.holder, issued.credential)])
        let trusted = try await registerTrustedIssuers()
        try await listGroup(issued, for: context)
        let admitted = await condition.isMet(
            context: ConnectContext(source: nil, target: consumer, identity: issued.holder))
        XCTAssertEqual(admitted, .met)

        // While listed, the write runs, on the group's list.
        var writes = 0
        let current = await GroupCredentialStatusCheck.check(
            issued.credential, presentedBy: issued.holder, requirement: requirement)
        let sequence = try await condition.performIfValid(
            issued.credential, presentedBy: issued.holder, at: consumer
        ) { status -> Int? in
            writes += 1
            return status.sequence
        }
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(sequence, current.sequence)

        // The node owner delists the group from the context.
        _ = try await trusted.set(keypath: "trustedIssuers.issuer.upsert", value: .object([
            "issuerId": .string(requirement.issuerDID), "displayName": .string("Delisted here"),
            "issuerKind": .string("organization"), "baseWeight": .float(1.0),
            "contexts": .list([.string("library.students")]), "status": .string("active"),
        ]), requester: nodeOwner)
        let groupOnly = try await GroupCredentialStatusCheck.performIfValid(
            issued.credential, presentedBy: issued.holder, requirement: requirement
        ) { $0.decision }
        XCTAssertEqual(groupOnly, .valid, "the premise: the group's check alone does not see a delisting")
        do {
            try await condition.performIfValid(issued.credential, presentedBy: issued.holder, at: consumer) { _ in
                writes += 1
            }
            XCTFail("a write ran after the node owner delisted the group")
        } catch let refusal as GroupCredentialNotValid {
            XCTAssertEqual(refusal.decision, .notTrustedByNode)
            XCTAssertEqual(refusal.status.sequence, current.sequence)
        }
        XCTAssertEqual(writes, 1)

        // Listed again, then revoked: refused as revoked.
        try await listGroup(issued, for: context)
        try await condition.performIfValid(issued.credential, presentedBy: issued.holder, at: consumer) { _ in
            writes += 1
        }
        XCTAssertEqual(writes, 2)
        try await CredentialStatusRegistry.shared.accept(try await signedList(
            issued, sequence: try XCTUnwrap(current.sequence) + 1, revoked: [issued.credentialID]))
        do {
            try await condition.performIfValid(issued.credential, presentedBy: issued.holder, at: consumer) { _ in
                writes += 1
            }
            XCTFail("a write ran on a revoked role")
        } catch let refusal as GroupCredentialNotValid {
            XCTAssertEqual(refusal.decision, .revoked)
        }

        // A condition with a fault never writes.
        var faulty = condition
        faulty.trustContextID = " "
        do {
            try await faulty.performIfValid(issued.credential, presentedBy: issued.holder, at: consumer) { _ in
                writes += 1
            }
            XCTFail("a write ran on a condition with a fault")
        } catch let refusal as GroupCredentialNotValid {
            XCTAssertEqual(refusal.decision, .notARoleCredential)
        }
        XCTAssertEqual(writes, 2)
    }

    /// A condition with a fault is no authorization, and an Agreement whose
    /// `groupRole` condition carries no trust context does not decode.
    func testAGroupRoleConditionThatCannotBeCheckedIsNoAuthorization() async throws {
        let anchor = try GroupAnchor(slug: "some-group")
        let good = GroupRoleCondition(
            name: "c", anchor: anchor, issuerDID: "did:key:z6MkhaXgBZDvotDkL5257faiztiGiC2QtKLGpbnnEGta2doK",
            role: TestRole.student, credentialKeypath: "identity.claims.staff", trustContextID: "c")
        XCTAssertNil(good.fault)
        var faults: [GroupRoleConditionFault: GroupRoleCondition] = [:]
        var condition = good
        condition.organizationAnchorID = "Not An Anchor"
        faults[.invalidAnchor] = condition
        condition = good
        condition.issuerDID = "did:web:example.org"
        faults[.issuerNotDIDKey] = condition
        condition = good
        condition.role = ""
        faults[.roleMissing] = condition
        condition = good
        condition.role = "staff"
        faults[.roleInvalid] = condition
        condition = good
        condition.credentialKeypath = "source.claims.staff"
        faults[.keypathNotRequesters] = condition
        condition = good
        condition.trustContextID = ""
        faults[.trustContextMissing] = condition
        XCTAssertEqual(Set(faults.keys), Set(GroupRoleConditionFault.allCases))
        // The edges the interop README states: a bare did:key: prefix, a
        // role of white space only and a bare identity. prefix are faults;
        // a keypath with white space at its ends is judged trimmed. A role
        // is never trimmed: it is a `GroupIdentifier` or it is invalid.
        var edges: [(GroupRoleConditionFault?, GroupRoleCondition)] = []
        condition = good
        condition.issuerDID = "did:key:"
        edges.append((.issuerNotDIDKey, condition))
        condition = good
        condition.role = " \t\n"
        edges.append((.roleInvalid, condition))
        condition = good
        condition.role = " " + TestRole.student
        edges.append((.roleInvalid, condition))
        condition = good
        condition.role = "Student"
        edges.append((.roleInvalid, condition))
        condition = good
        condition.credentialKeypath = " identity. "
        edges.append((.keypathNotRequesters, condition))
        condition = good
        condition.credentialKeypath = " identity.claims.staff\n"
        edges.append((nil, condition))
        for (fault, edge) in edges {
            XCTAssertEqual(edge.fault, fault, "\(edge.issuerDID) \(edge.role.debugDescription) \(edge.credentialKeypath.debugDescription)")
        }
        XCTAssertEqual(edges.last?.1.credentialPath, "claims.staff")
        let cell = await GeneralCell(owner: try await identity("consumer:faults"))
        XCTAssertTrue(cell.isAuthorizationEnforcingCondition(good))
        for (fault, faulty) in faults {
            XCTAssertEqual(faulty.fault, fault)
            XCTAssertNil(faulty.requirement, fault.rawValue)
            XCTAssertFalse(cell.isAuthorizationEnforcingCondition(faulty), fault.rawValue)
        }

        var object = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: try JSONEncoder().encode(good)) as? [String: Any])
        object["trustContextID"] = nil
        XCTAssertThrowsError(try JSONDecoder().decode(
            GroupRoleCondition.self, from: try JSONSerialization.data(withJSONObject: object)))
    }

    func testAnActorWritesItsOwnStateInsideTheFence() async throws {
        let issued = try await issued()
        let book = StaffBook()
        let landed = LandedFlag()
        let arrival = TaskBox()
        let current = await GroupCredentialStatusCheck.check(
            issued.credential, presentedBy: issued.holder, requirement: issued.requirement)
        let revoking = try await signedList(
            issued, sequence: try XCTUnwrap(current.sequence) + 1, revoked: [issued.credentialID])

        // While the actor's write runs, a revoking list arrives. It waits
        // for the write; the actor's state changed on the valid role.
        let sequence = try await book.add(
            "ada", issued.credential, by: issued.holder, requirement: issued.requirement
        ) {
            arrival.task = Task {
                try? await CredentialStatusRegistry.shared.accept(revoking)
                landed.set()
            }
            let until = Date().addingTimeInterval(0.3)
            while Date() < until {
                XCTAssertFalse(landed.isSet, "a status list landed inside the actor's write")
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
        XCTAssertEqual(sequence, current.sequence)
        await arrival.task?.value
        XCTAssertTrue(landed.isSet)
        let afterFirst = await book.staff
        XCTAssertEqual(afterFirst, ["ada"])

        // The next write sees the revocation and does not run.
        do {
            _ = try await book.add("ada-again", issued.credential, by: issued.holder, requirement: issued.requirement) {}
            XCTFail("the actor wrote on a revoked role")
        } catch let notValid as GroupCredentialNotValid {
            XCTAssertEqual(notValid.decision, .revoked)
        }
        let afterSecond = await book.staff
        XCTAssertEqual(afterSecond, ["ada"])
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

/// A consumer's own actor: the write changes its isolated state directly.
private actor StaffBook {
    var staff: Set<String> = []

    func add(
        _ id: String,
        _ credential: VCClaim,
        by requester: Identity,
        requirement: GroupRoleRequirement,
        whileWriting: @Sendable () -> Void
    ) async throws -> Int? {
        try await GroupCredentialStatusCheck.performIfValid(
            credential, presentedBy: requester, requirement: requirement
        ) { status in
            whileWriting()
            self.staff.insert(id)
            return status.sequence
        }
    }
}
