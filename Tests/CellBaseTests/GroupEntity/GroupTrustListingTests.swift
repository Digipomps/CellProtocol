// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
import CellBaseTestSupport
@_spi(Testing) @_spi(CellRuntimeRecovery) @testable import CellBase

// `trust.list` (design §8 "GroupDirectoryCell", G18): a group's credentials
// count in a consumer context only once the node owner lists the group's
// issuer for that context in TrustedIssuers.
//   founding grants no trust; listing does     testAGroupIsTrustedOnlyWhereTheNodeOwnerListsIt
//   two contexts, neither overwrites the other  testTwoConsumerContextsDoNotOverwriteEachOther
//   a context for another claim is refused      testAContextHoldingAnotherClaimIsRefused
//   TrustedIssuers must be the node owner's     testTrustListingNeedsTheNodeOwnersTrustedIssuers
//   listings at once lose nothing               testListingsAtOnceKeepEveryContextAndRefuseAllButOnePolicy
//   one context, one group                      testAContextNamesOneGroupEvenWithTheSameCredentialType
//   a stored policy kept only when equal        testAStoredPolicyIsKeptOnlyWhenEveryFieldAgrees
//   a suspended issuer is not listed            testASuspendedIssuerIsRefused
//   G17 through ProvedClaimCondition            testAProvedClaimConditionAdmitsOnlyRolesOfTheGroupListedForItsContext
//   a role is listed by catalogue id, not label testAListingNamesTheRoleByItsCatalogueIDNeverByItsLabel
//     (PDD iterasjon 6, I6-1 punkt 7: test.ge.ids-before-genesis)
final class GroupTrustListingTests: GroupDirectoryTestCase {

    /// Long enough that the tests hold whenever they run: the evaluation
    /// counts on the wall clock, not the test clock.
    private static let validUntil = "2099-06-30T00:00:00Z"
    private static let longAge: Double = 100 * 366 * 24 * 60 * 60

    private func listPayload(
        _ anchor: GroupAnchor, context: String, expected: String = TestRole.student
    ) -> Object {
        [
            DirectoryField.anchorID: .string(anchor.id),
            DirectoryField.contextID: .string(context),
            DirectoryField.claimPath: .string("credentialSubject.role"),
            DirectoryField.expectedValue: .string(expected),
            DirectoryField.maximumCredentialAgeSeconds: .float(Self.longAge),
        ]
    }

    /// What TrustedIssuers decides on `credential` in `context`, asked by its
    /// holder: `trusted`, `untrusted`, or the error text it answered.
    private func decision(
        on credential: VCClaim, issuer: String, context: String, holder: Identity
    ) async throws -> (decision: String, reasons: [ValueType]) {
        let found = try await resolver.cellAtEndpoint(endpoint: "cell:///TrustedIssuers", requester: holder)
        let cell = try XCTUnwrap(found as? Meddle)
        let answer = try await cell.set(keypath: "trustedIssuers.evaluate", value: .object([
            "issuerId": .string(issuer), "contextId": .string(context),
            "requesterId": .string(try holder.did()),
            "candidateVc": .object(try JSONDecoder().decode(Object.self, from: try JSONEncoder().encode(credential))),
        ]), requester: holder)
        switch answer {
        case .object(let body)?:
            guard case .string(let decision)? = body["decision"], case .list(let reasons)? = body["reasons"] else {
                throw GroupEntityTestFailure(what: "evaluate answered \(body)")
            }
            return (decision, reasons)
        case .string(let text)?:
            return (text, [])
        default:
            throw GroupEntityTestFailure(what: "evaluate answered \(String(describing: answer))")
        }
    }

    private func held(_ stage: GroupStage, holder: Identity) async throws -> VCClaim {
        let credentialID = try await issueRoleThroughTheGroup(stage, to: holder, validUntil: Self.validUntil)
        return try await credential(credentialID, of: stage, heldBy: holder)
    }

    private func contexts(of issuer: String) async throws -> [ValueType]? {
        let profile = try await TrustedIssuerReading(resolver: resolver, owner: nodeOwner).issuers().first {
            $0["issuerId"] == .string(issuer)
        }
        guard case .list(let contexts)? = profile?["contexts"] else { return nil }
        return contexts
    }

    func testAGroupIsTrustedOnlyWhereTheNodeOwnerListsIt() async throws {
        let stage = try await startStage()
        try await registerTrustedIssuers()
        let holder = try await identity("student:ada")
        let credential = try await held(stage, holder: holder)
        let issuer = try await issuerDID(of: stage)
        let reading = TrustedIssuerReading(resolver: resolver, owner: nodeOwner)

        // Founded and signing, and trusted nowhere.
        let awaited1 = try await reading.issuers()
        XCTAssertEqual(awaited1, [], "founding the group listed its issuer")
        let awaited2 = try await reading.policies()
        XCTAssertEqual(awaited2, [])
        let before = try await decision(on: credential, issuer: issuer, context: "membership", holder: holder)
        XCTAssertNotEqual(before.decision, "trusted")

        let listed = try await directorySet(
            GroupDirectoryContract.trustList, listPayload(stage.definition.anchor, context: "membership"), as: nodeOwner)
        XCTAssertEqual(listed[DirectoryField.issuerDID], .string(issuer))
        XCTAssertEqual(listed[DirectoryField.contextID], .string("membership"))
        XCTAssertEqual(listed[DirectoryField.policyWritten], .bool(true))
        let after = try await decision(on: credential, issuer: issuer, context: "membership", holder: holder)
        XCTAssertEqual(after.decision, "trusted", "\(after.reasons)")
        XCTAssertTrue(after.reasons.contains(.string("revocation_status_valid")), "\(after.reasons)")
        XCTAssertTrue(after.reasons.contains(.string("vc_signature_valid")), "\(after.reasons)")

        // Listed for students, a supervisor's role does not count there.
        let teacher = try await identity("supervisor:bo")
        let teacherID = try await issueRoleThroughTheGroup(stage, to: teacher, role: TestRole.supervisor, validUntil: Self.validUntil)
        let teachers = try await self.credential(teacherID, of: stage, heldBy: teacher)
        let refused = try await decision(on: teachers, issuer: issuer, context: "membership", holder: teacher)
        XCTAssertEqual(refused.decision, "untrusted")
        XCTAssertTrue(refused.reasons.contains(.string("claim_predicate_not_met")), "\(refused.reasons)")
    }

    /// The node owner never types the role: a listing for the role claim
    /// names an id the group's catalogue holds. A label, the word the label
    /// came from, or an id the catalogue does not give is refused, and
    /// nothing is written.
    func testAListingNamesTheRoleByItsCatalogueIDNeverByItsLabel() async throws {
        let stage = try await startStage()
        try await registerTrustedIssuers()
        let anchor = stage.definition.anchor
        let reading = TrustedIssuerReading(resolver: resolver, owner: nodeOwner)
        guard case .closed(let roles) = stage.definition.initialRoles,
              let student = roles.first(where: { $0.id == TestRole.student }) else {
            return XCTFail("the fixture group has a closed catalogue with the student role")
        }
        for refused in Array(student.labels.values) + ["student", " " + student.id, student.id.uppercased(), TestRole.alumnus] {
            let refusal = await directoryRefusal {
                try await self.directorySet(
                    GroupDirectoryContract.trustList, self.listPayload(anchor, context: "membership", expected: refused),
                    as: self.nodeOwner)
            }
            XCTAssertEqual(refusal, "trust_role_unknown", refused.debugDescription)
        }
        let nothingWritten = try await reading.policies()
        XCTAssertEqual(nothingWritten, [], "a refused listing wrote a policy")
        let noIssuer = try await reading.issuers()
        XCTAssertEqual(noIssuer, [])

        let listed = try await directorySet(
            GroupDirectoryContract.trustList, listPayload(anchor, context: "membership", expected: student.id),
            as: nodeOwner)
        XCTAssertEqual(listed[DirectoryField.policyWritten], .bool(true))
        let policy = try await reading.policies().first { $0["contextId"] == .string("membership") }
        guard case .object(let claim)? = policy?["claimSchema"] else {
            return XCTFail("the context holds no claim")
        }
        XCTAssertEqual(claim["expectedValue"], .string(student.id))

        // A claim the group's role credential does not carry is not a role:
        // it is listed as given.
        var admitted = listPayload(anchor, context: "eid-members", expected: "national-id:NO")
        admitted[DirectoryField.claimPath] = .string("credentialSubject.admittedVia")
        let other = try await directorySet(GroupDirectoryContract.trustList, admitted, as: nodeOwner)
        XCTAssertEqual(other[DirectoryField.contextID], .string("eid-members"))
    }

    func testTwoConsumerContextsDoNotOverwriteEachOther() async throws {
        let first = try await startStage()
        let other = try await secondGroup()
        try await startNode([first.definition, other.definition])
        let stage = try await stageOnCurrentNode(
            parties: first.parties, definition: first.definition, verifier: first.verifier)
        let trusted = try await registerTrustedIssuers()
        let holder = try await identity("student:ada")
        let credential = try await held(stage, holder: holder)
        let issuer = try await issuerDID(of: stage)
        // A context the node owner set up by hand, for another issuer.
        _ = try await trusted.set(keypath: "trustedIssuers.policy.upsert", value: .object([
            "contextId": .string("library"), "displayName": .string("Library"),
            "threshold": .float(0.9), "maximumCredentialAgeSeconds": .float(3_600), "status": .string("active"),
        ]), requester: nodeOwner)
        let handMade = try await TrustedIssuerReading(resolver: resolver, owner: nodeOwner).policies()
        XCTAssertEqual(handMade.count, 1)

        let anchor = stage.definition.anchor
        let membership = try await directorySet(GroupDirectoryContract.trustList, listPayload(anchor, context: "membership"), as: nodeOwner)
        let seminar = try await directorySet(GroupDirectoryContract.trustList, listPayload(anchor, context: "seminar"), as: nodeOwner)
        XCTAssertEqual(membership[DirectoryField.policyWritten], .bool(true))
        XCTAssertEqual(seminar[DirectoryField.policyWritten], .bool(true))
        let awaited3 = try await contexts(of: issuer)
        XCTAssertEqual(awaited3, [.string("membership"), .string("seminar")],
                       "the second context replaced the first")
        for context in ["membership", "seminar"] {
            let answer = try await decision(on: credential, issuer: issuer, context: context, holder: holder)
            XCTAssertEqual(answer.decision, "trusted", "\(context): \(answer.reasons)")
        }

        // Listing again changes nothing.
        let again = try await directorySet(GroupDirectoryContract.trustList, listPayload(anchor, context: "membership"), as: nodeOwner)
        XCTAssertEqual(again[DirectoryField.policyWritten], .bool(false))
        let awaited4 = try await contexts(of: issuer)
        XCTAssertEqual(awaited4, [.string("membership"), .string("seminar")])
        let policies = try await TrustedIssuerReading(resolver: resolver, owner: nodeOwner).policies()
        XCTAssertEqual(Set(policies.compactMap { $0["contextId"] }), [.string("library"), .string("membership"), .string("seminar")])
        XCTAssertEqual(policies.first { $0["contextId"] == .string("library") }, handMade.first,
                       "the hand-made context was touched")

        // A second group, whose credentials are of another type: the context
        // names one type, so it is refused there and listed in its own.
        let otherIssuer = try XCTUnwrap(try? IdentityLinkProtocolService.did(for: other.definition.custodianKey))
        let shared = await directoryRefusal {
            try await self.directorySet(GroupDirectoryContract.trustList,
                                        self.listPayload(other.definition.anchor, context: "membership"), as: self.nodeOwner)
        }
        XCTAssertEqual(shared, "trust_context_conflict")
        let own = try await directorySet(
            GroupDirectoryContract.trustList, listPayload(other.definition.anchor, context: "second-membership"), as: nodeOwner)
        XCTAssertEqual(own[DirectoryField.policyWritten], .bool(true))
        let awaited5 = try await contexts(of: otherIssuer)
        XCTAssertEqual(awaited5, [.string("second-membership")])
        let awaited6 = try await contexts(of: issuer)
        XCTAssertEqual(awaited6, [.string("membership"), .string("seminar")])
    }

    func testAContextHoldingAnotherClaimIsRefused() async throws {
        let stage = try await startStage()
        try await registerTrustedIssuers()
        let anchor = stage.definition.anchor
        let reading = TrustedIssuerReading(resolver: resolver, owner: nodeOwner)
        try await directorySet(GroupDirectoryContract.trustList, listPayload(anchor, context: "membership"), as: nodeOwner)
        let policies = try await reading.policies()
        let issuers = try await reading.issuers()

        let conflict = await directoryRefusal {
            try await self.directorySet(
                GroupDirectoryContract.trustList,
                self.listPayload(anchor, context: "membership", expected: TestRole.supervisor), as: self.nodeOwner)
        }
        XCTAssertEqual(conflict, "trust_context_conflict")
        let awaited7 = try await reading.policies()
        XCTAssertEqual(awaited7, policies, "the conflicting listing changed a policy")
        let awaited8 = try await reading.issuers()
        XCTAssertEqual(awaited8, issuers)

        var looser = listPayload(anchor, context: "membership")
        looser[DirectoryField.requireRevocationCheck] = .bool(false)
        let unchecked = await directoryRefusal {
            try await self.directorySet(GroupDirectoryContract.trustList, looser, as: self.nodeOwner)
        }
        XCTAssertEqual(unchecked, "trust_context_conflict", "a listing dropped the revocation check of a context")
        let awaited9 = try await reading.policies()
        XCTAssertEqual(awaited9, policies)
    }

    func testTrustListingNeedsTheNodeOwnersTrustedIssuers() async throws {
        let stage = try await startStage()
        let anchor = stage.definition.anchor
        func list(_ payload: Object) async -> String? {
            await directoryRefusal {
                try await self.directorySet(GroupDirectoryContract.trustList, payload, as: self.nodeOwner)
            }
        }
        let awaited10 = await list(listPayload(anchor, context: "membership"))
        XCTAssertEqual(awaited10, "trusted_issuers_unavailable")

        let stranger = try await identity("stranger")
        let foreign = try await registerTrustedIssuers(owner: stranger)
        let awaited11 = await list(listPayload(anchor, context: "membership"))
        XCTAssertEqual(awaited11, "trusted_issuers_unavailable",
                       "a TrustedIssuers the node owner does not own was written")
        let held = try await TrustedIssuerReading(resolver: resolver, owner: stranger).policies()
        XCTAssertEqual(held, [])
        _ = foreign

        var unknown = listPayload(anchor, context: "membership")
        unknown[DirectoryField.anchorID] = .string("entity:nobody-here")
        let awaited12 = await list(unknown)
        XCTAssertEqual(awaited12, "not_registered")
        var noContext = listPayload(anchor, context: "membership")
        noContext[DirectoryField.contextID] = .string("")
        let awaited13 = await list(noContext)
        XCTAssertNotNil(awaited13)
        var noAge = listPayload(anchor, context: "membership")
        noAge[DirectoryField.maximumCredentialAgeSeconds] = .float(0)
        let awaited14 = await list(noAge)
        XCTAssertNotNil(awaited14)
    }

    // MARK: Listings at once, and what a context already holds

    private func listRefusal(_ payload: Object) async -> String? {
        await directoryRefusal {
            try await self.directorySet(GroupDirectoryContract.trustList, payload, as: self.nodeOwner)
        }
    }

    /// Runs every listing at once; the outcomes in the order given, nil for
    /// one that went through.
    private func listAtOnce(_ payloads: [Object]) async -> [String?] {
        await withTaskGroup(of: (Int, String?).self) { tasks in
            for (index, payload) in payloads.enumerated() {
                tasks.addTask { (index, await self.listRefusal(payload)) }
            }
            var outcomes = [String?](repeating: "not run", count: payloads.count)
            for await (index, outcome) in tasks {
                outcomes[index] = outcome
            }
            return outcomes
        }
    }

    func testListingsAtOnceKeepEveryContextAndRefuseAllButOnePolicy() async throws {
        let stage = try await startStage()
        try await resolver.registerNamedEmitCell(
            name: "TrustedIssuers", emitCell: await WidenedTrustedIssuerCell(owner: nodeOwner),
            scope: .scaffoldUnique, identity: nodeOwner)
        let anchor = stage.definition.anchor
        let issuer = try await issuerDID(of: stage)

        // An issuer TrustedIssuers has never listed, four contexts at once.
        let contexts = ["membership", "seminar", "library", "quota"]
        let listed = await listAtOnce(contexts.map { listPayload(anchor, context: $0) })
        XCTAssertEqual(listed, [nil, nil, nil, nil])
        let held = try await self.contexts(of: issuer)
        XCTAssertEqual(held, contexts.sorted().map(ValueType.string), "a listing that answered success lost its context")

        // One new context, a claim for each role of the catalogue at once:
        // one is written, the others refused, and the stored claim is the
        // one that went through. A listing names roles by catalogue id only.
        let values = [TestRole.student, TestRole.researcher, TestRole.supervisor]
        let claimed = await listAtOnce(values.map { listPayload(anchor, context: "shared", expected: $0) })
        XCTAssertEqual(claimed.filter { $0 == nil }.count, 1, "\(claimed)")
        XCTAssertEqual(claimed.filter { $0 == "trust_context_conflict" }.count, values.count - 1, "\(claimed)")
        let winner = try XCTUnwrap(claimed.firstIndex(where: { $0 == nil }))
        let policy = try await TrustedIssuerReading(resolver: resolver, owner: nodeOwner).policies()
            .first { $0["contextId"] == .string("shared") }
        guard case .object(let claim)? = policy?["claimSchema"] else {
            return XCTFail("the shared context holds no claim")
        }
        XCTAssertEqual(claim["expectedValue"], .string(values[winner]), "another listing's claim overwrote the answered one")
    }

    func testAContextNamesOneGroupEvenWithTheSameCredentialType() async throws {
        try await startNode([])
        try await registerTrustedIssuers()
        let ada = try await identity("founder:ada")
        let bo = try await identity("founder:bo")
        let first = try await declareThroughTheDirectory(slug: "chess-club", displayName: "Chess club", founders: [ada])
        let second = try await declareThroughTheDirectory(slug: "go-club", displayName: "Go club", founders: [bo])
        XCTAssertEqual(first.definition.credentialType, second.definition.credentialType,
                       "the premise: both groups issue the default type")
        let firstIssuer = try IdentityLinkProtocolService.did(for: first.definition.custodianKey)
        let secondIssuer = try IdentityLinkProtocolService.did(for: second.definition.custodianKey)

        let listed = await listRefusal(listPayload(first.definition.anchor, context: "membership"))
        XCTAssertNil(listed)
        let reading = TrustedIssuerReading(resolver: resolver, owner: nodeOwner)
        let policies = try await reading.policies()
        let shared = await listRefusal(listPayload(second.definition.anchor, context: "membership"))
        XCTAssertEqual(shared, "trust_context_conflict", "a second group's credentials would count in the first's context")
        let awaited1 = try await reading.policies()
        XCTAssertEqual(awaited1, policies)
        let awaited2 = try await contexts(of: secondIssuer)
        XCTAssertNil(awaited2, "the refused group's issuer was listed")
        let own = await listRefusal(listPayload(second.definition.anchor, context: "go-membership"))
        XCTAssertNil(own)
        let awaited3 = try await contexts(of: firstIssuer)
        XCTAssertEqual(awaited3, [.string("membership")])
        let awaited4 = try await contexts(of: secondIssuer)
        XCTAssertEqual(awaited4, [.string("go-membership")])
    }

    func testAStoredPolicyIsKeptOnlyWhenEveryFieldAgrees() async throws {
        let stage = try await startStage()
        let trusted = try await registerTrustedIssuers()
        let anchor = stage.definition.anchor
        let issuer = try await issuerDID(of: stage)
        let reading = TrustedIssuerReading(resolver: resolver, owner: nodeOwner)
        let asked = GroupTrustContext(
            contextID: "membership", claimPath: "credentialSubject.role", expectedValue: TestRole.student,
            maximumCredentialAgeSeconds: Self.longAge)
        let stated = GroupEntityHost.trustPolicy(asked, credentialType: stage.definition.credentialType)

        // Looser or other in one field each, written by hand beforehand.
        let changes: [(String, ValueType)] = [
            ("requireSubjectBinding", .bool(false)),
            ("acceptedDidMethods", .list([])),
            ("maximumCredentialAgeSeconds", .float(Self.longAge * 2)),
            ("threshold", .float(0.1)),
            ("requireIndependentSources", .integer(1)),
            ("maxGraphDepth", .integer(5)),
            ("acceptedIssuerKinds", .list([.string("person")])),
            ("timeDecayHalfLifeDays", .float(30)),
        ]
        for (index, (field, value)) in changes.enumerated() {
            let context = "loose-\(index)"
            var policy = stated
            policy["contextId"] = .string(context)
            policy[field] = value
            _ = try await trusted.set(keypath: "trustedIssuers.policy.upsert", value: .object(policy), requester: nodeOwner)
            let before = try await reading.policies()
            let refusal = await listRefusal(listPayload(anchor, context: context))
            XCTAssertEqual(refusal, "trust_context_conflict", "a context whose \(field) differs took the listing")
            let after = try await reading.policies()
            XCTAssertEqual(after, before, field)
        }
        let awaited1 = try await contexts(of: issuer)
        XCTAssertNil(awaited1, "the issuer was listed for a context it was refused in")

        // Listed once, a listing that asks a tighter age is refused, not
        // answered with the age the context had.
        let listed = await listRefusal(listPayload(anchor, context: "membership"))
        XCTAssertNil(listed)
        var tighter = listPayload(anchor, context: "membership")
        tighter[DirectoryField.maximumCredentialAgeSeconds] = .float(3_600)
        let tightened = await listRefusal(tighter)
        XCTAssertEqual(tightened, "trust_context_conflict")

        // The display name is the only field that may differ.
        var named = stated
        named["contextId"] = .string("named")
        named["displayName"] = .string("Membership, by hand")
        _ = try await trusted.set(keypath: "trustedIssuers.policy.upsert", value: .object(named), requester: nodeOwner)
        let kept = try await directorySet(GroupDirectoryContract.trustList, listPayload(anchor, context: "named"), as: nodeOwner)
        XCTAssertEqual(kept[DirectoryField.policyWritten], .bool(false))
        let awaited2 = try await contexts(of: issuer)
        XCTAssertEqual(awaited2, [.string("membership"), .string("named")])
    }

    func testASuspendedIssuerIsRefused() async throws {
        let stage = try await startStage()
        let trusted = try await registerTrustedIssuers()
        let anchor = stage.definition.anchor
        let issuer = try await issuerDID(of: stage)
        let reading = TrustedIssuerReading(resolver: resolver, owner: nodeOwner)
        for status in ["suspended", "revoked"] {
            _ = try await trusted.set(keypath: "trustedIssuers.issuer.upsert", value: .object([
                "issuerId": .string(issuer), "displayName": .string("Held back"),
                "contexts": .list([.string("elsewhere")]), "status": .string(status),
            ]), requester: nodeOwner)
            let issuers = try await reading.issuers()
            let refusal = await listRefusal(listPayload(anchor, context: "membership"))
            XCTAssertEqual(refusal, "trusted_issuer_not_active", status)
            let policies = try await reading.policies()
            XCTAssertEqual(policies, [], "a refused listing wrote a policy (\(status))")
            let after = try await reading.issuers()
            XCTAssertEqual(after, issuers, status)
        }
    }

    /// G17 as a consumer meets it: an Agreement template with a
    /// `ProvedClaimCondition` (a credential type and `credentialSubject.role`)
    /// admits the holder of a role of the group the node owner listed for
    /// its context, refuses the same role from a group the node owner did
    /// not list, and refuses the listed group's role once it is revoked and
    /// the node's mirror holds the new list.
    func testAProvedClaimConditionAdmitsOnlyRolesOfTheGroupListedForItsContext() async throws {
        freshAuthVerifier = StubFreshAuthVerifier()
        try await startNode([])
        let trusted = try await registerTrustedIssuers()
        let chessFounder = try await identity("founder:chess", displayName: "chess founder")
        let goFounder = try await identity("founder:go", displayName: "go founder")
        let chess = try await declareThroughTheDirectory(slug: "chess-club", displayName: "Chess club", founders: [chessFounder])
        let go = try await declareThroughTheDirectory(slug: "go-club", displayName: "Go club", founders: [goFounder])
        XCTAssertEqual(chess.definition.credentialType, go.definition.credentialType,
                       "the premise: both groups issue the same credential type")
        let chessStage = try await declaredStage(chess.definition, founders: [chessFounder])
        try await createGroupThroughTheGroupCell(chessStage)
        let goStage = try await declaredStage(go.definition, founders: [goFounder])
        try await createGroupThroughTheGroupCell(goStage)
        let ada = try await identity("student:ada")
        let bo = try await identity("student:bo")
        let adaID = try await issueRoleThroughTheGroup(chessStage, to: ada, validUntil: Self.validUntil)
        let adas = try await credential(adaID, of: chessStage, heldBy: ada)
        let boID = try await issueRoleThroughTheGroup(goStage, to: bo, validUntil: Self.validUntil)
        let bos = try await credential(boID, of: goStage, heldBy: bo)

        // The node owner lists the chess club, and only it, for the context.
        _ = try await directorySet(
            GroupDirectoryContract.trustList, listPayload(chess.definition.anchor, context: "membership"), as: nodeOwner)

        // ProvedClaimCondition reads the holder's credential and the node's
        // TrustedIssuers through the process's resolver.
        let previousResolver = CellBase.defaultCellResolver
        defer { CellBase.defaultCellResolver = previousResolver }
        let process = MockCellResolver()
        CellBase.defaultCellResolver = process
        for (holder, held) in [(ada, adas), (bo, bos)] {
            let anchor = TestEmitCell(owner: holder, uuid: "entity-anchor-\(UUID().uuidString)")
            _ = try await anchor.set(
                keypath: "claims.membership_role", value: .verifiableCredential(held), requester: holder)
            try await process.registerNamedEmitCell(
                name: "EntityAnchor", emitCell: anchor, scope: .identityUnique, identity: holder)
        }
        try await process.registerNamedEmitCell(
            name: "TrustedIssuers", emitCell: trusted, scope: .scaffoldUnique, identity: nodeOwner)

        let condition = ProvedClaimCondition(
            name: "membership",
            statement: "identity.claims.membership_role = \"\(TestRole.student)\"",
            requiredCredentialType: chess.definition.credentialType,
            subjectClaimPath: "credentialSubject.role")
        let consumerOwner = try await identity("consumer:house")
        func consumer() async -> GeneralCell {
            let cell = await GeneralCell(owner: consumerOwner)
            cell.agreementAdmissionPolicy = .automaticWhenConditionsMet
            cell.agreementTemplate.conditions = [condition]
            cell.agreementTemplate.grants = [Grant("Open the door", keypath: "house.door", permission: "-w--")]
            return cell
        }
        func admit(_ holder: Identity, to cell: GeneralCell) async -> AgreementState {
            let request = Agreement(owner: consumerOwner)
            request.conditions = [condition]
            request.grants = [Grant("Open the door", keypath: "house.door", permission: "-w--")]
            return await cell.addAgreement(request, for: holder)
        }
        let house = await consumer()
        XCTAssertTrue(house.isAuthorizationEnforcingCondition(condition))

        let admitted = await admit(ada, to: house)
        XCTAssertEqual(admitted, .signed, "a role of the listed group was refused")
        let opens = await house.validateAccess("-w--", at: "house.door", for: ada)
        XCTAssertTrue(opens)
        let unlisted = await admit(bo, to: house)
        XCTAssertNotEqual(unlisted, .signed, "a role of a group nobody listed was admitted")
        let boOpens = await house.validateAccess("-w--", at: "house.door", for: bo)
        XCTAssertFalse(boOpens)
        let boEvaluation = try await decision(
            on: bos, issuer: try go.definition.issuerDID(), context: "membership", holder: bo)
        XCTAssertTrue(boEvaluation.reasons.contains(.string("issuer_not_registered_or_inactive")), "\(boEvaluation.reasons)")

        // Revoked by the chess club's owners; the node's mirror has the list.
        let revoke = try await createProposal(revokeRequest([adaID]), in: chessStage.group, as: chessFounder)
        let decided = try await decide(revoke, in: chessStage.group, as: chessFounder)
        XCTAssertEqual(decided[Proposal.status], .string("signed"))
        let mirrored = await CredentialStatusRegistry.shared.status(
            issuerDID: try chess.definition.issuerDID(), credentialID: adaID)
        XCTAssertEqual(mirrored, .revoked)
        let afterRevocation = await condition.isMet(context: ConnectContext(source: nil, target: house, identity: ada))
        XCTAssertEqual(afterRevocation, .unresolved)
        let again = await admit(ada, to: await consumer())
        XCTAssertNotEqual(again, .signed, "a revoked role was admitted")
    }
}

/// TrustedIssuers that waits before every write, so listings that are not
/// kept apart overlap between their reads and their writes.
final class WidenedTrustedIssuerCell: TrustedIssuerCell {
    override func set(keypath: String, value: ValueType, requester: Identity) async throws -> ValueType? {
        try? await Task.sleep(nanoseconds: 20_000_000)
        return try await super.set(keypath: keypath, value: value, requester: requester)
    }
}
