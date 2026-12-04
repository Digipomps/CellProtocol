// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
import CellBaseTestSupport
@_spi(Testing) @_spi(CellRuntimeRecovery) @testable import CellBase

// The group's signed status list on `status.list`, and a node that relies on
// the group keeping its mirror of that list fresh (design §8 "Status on
// another node", G7, G14). The relying node has a registry and an anchor
// store of its own; it reads the group cell as any requester who proves a
// key.
//   status.list: who reads what, in which phase   testStatusListServesTheGroupsSignedListToAnyoneWhoProvesAKey
//   a mirror follows revocations                   testAMirrorOnAnotherNodeFollowsTheGroupsRevocations
//   only the trusted group's list is installed     testOnlyTheTrustedGroupsListIsInstalled
//   rollback refused across a restart              testAnOlderListIsRefusedAfterTheRelyingNodeRestarts
//   marks first                                    testNothingIsInstalledOnMarksTheNodeCannotKeep
//   unknown when it cannot refresh                 testAMirrorThatCannotRefreshTurnsUnknown
//   a replayed old answer goes stale               testAReplayedAnswerGoesStaleAndDoesNotHideARevocation
//   only the group's own statement counts          testOnlyTheGroupsOwnStatementForThisListMakesItFresh
//   refresh well inside the window                 testTheRefreshIntervalIsWellInsideTheWindow
//   the loop                                       testTheMirrorKeepsRefreshingOnItsOwn
//   the host's one-line mirror                     testTheHostMakesAMirrorForItsNode
final class GroupStatusMirrorTests: GroupHostStartTestCase {
    private var relyingDirectory: URL!

    override func setUp() async throws {
        try await super.setUp()
        relyingDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("relying-node-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: relyingDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let relyingDirectory {
            try? FileManager.default.removeItem(at: relyingDirectory)
        }
        relyingDirectory = nil
        try await super.tearDown()
    }

    private var relyingStore: FileGroupNodeAnchorStore {
        FileGroupNodeAnchorStore(directory: relyingDirectory)
    }

    private func endpoint(_ stage: GroupStage) -> String {
        "cell:///\(stage.definition.names.group)"
    }

    private func trusted(_ stage: GroupStage) async throws -> GroupTrustedIssuer {
        GroupTrustedIssuer(anchor: stage.definition.anchor, issuerDID: try await issuerDID(of: stage))
    }

    private func statusList(_ stage: GroupStage, as requester: Identity) async throws -> Object {
        let value = try await stage.group.get(keypath: GroupEntityContract.statusList, requester: requester)
        guard case .object(let object) = value else {
            throw GroupEntityTestFailure(what: "status.list answered \(value)")
        }
        return object
    }

    private func listBytes(_ stage: GroupStage) async throws -> Data {
        try await answer(stage).statusListJSON
    }

    /// The group's `status.list` answer, as a relying node reads it.
    private func answer(_ stage: GroupStage) async throws -> GroupStatusListAnswer {
        let stranger = try await identity("stranger:relying-node")
        guard let answer = GroupStatusListAnswer(.object(try await statusList(stage, as: stranger))) else {
            throw GroupEntityTestFailure(what: "status.list carries no list")
        }
        return answer
    }

    /// The relying node's clock: the test node's, so the group's statements
    /// and the node's checks are read on one clock.
    private var nodeClock: @Sendable () -> Date {
        let clock = self.clock!
        return { clock.now }
    }

    private func revoke(_ credentialID: String, in stage: GroupStage) async throws {
        let revoke = try await createProposal(revokeRequest([credentialID]), in: stage.group, as: stage.founder)
        let decided = try await decide(revoke, in: stage.group, as: stage.founder)
        XCTAssertEqual(decided[Proposal.status], .string("signed"))
    }

    private func signed(
        _ list: OrganizationRoleStatusList, by signer: Identity
    ) async throws -> Data {
        var list = list
        list.signature = try await signer.sign(data: try list.canonicalPayloadData())
        return try JSONEncoder().encode(list)
    }

    private func roleCheck(
        _ credential: VCClaim, of stage: GroupStage, on registry: CredentialStatusRegistry
    ) async throws -> GroupCredentialStatus {
        await GroupCredentialStatusCheck.check(
            credential, anchor: stage.definition.anchor, issuerDID: try await issuerDID(of: stage), registry: registry,
            now: clock.now)
    }

    // MARK: status.list

    func testStatusListServesTheGroupsSignedListToAnyoneWhoProvesAKey() async throws {
        let stage = try await startStage(create: false)
        let stranger = try await identity("stranger:eve")
        await assertGroupError(.notReady(nil), "status.list before the group exists") {
            try await self.statusList(stage, as: stranger)
        }
        try await createGroupThroughTheGroupCell(stage)

        let answer = try await statusList(stage, as: stranger)
        typealias ListField = GroupEntityCell.StatusListField
        XCTAssertEqual(Set(answer.keys), [
            ListField.statusListJSON, ListField.freshnessJSON, ListField.issuerDID, ListField.organizationAnchorID,
            ListField.sequence, ListField.heartbeatSeconds,
        ])
        guard case .data(let bytes)? = answer[ListField.statusListJSON] else {
            return XCTFail("no signed list")
        }
        let list = try JSONDecoder().decode(OrganizationRoleStatusList.self, from: bytes)
        XCTAssertTrue(list.signatureIsValid())
        let issuer = try await issuerDID(of: stage)
        XCTAssertEqual(list.issuerDID, issuer)
        XCTAssertEqual(list.issuerDID, try IdentityLinkProtocolService.did(for: stage.definition.custodianKey))
        XCTAssertEqual(list.organizationAnchorID, stage.definition.anchor.id)
        XCTAssertEqual(answer[ListField.issuerDID], .string(issuer))
        XCTAssertEqual(answer[ListField.organizationAnchorID], .string(stage.definition.anchor.id))
        XCTAssertEqual(answer[ListField.sequence], .integer(list.sequence))
        XCTAssertEqual(answer[ListField.heartbeatSeconds], .integer(Int(GroupEntityHost.heartbeatInterval)))
        // Beside it, the custodian's signed word that it is the current list,
        // dated on the host's clock.
        guard case .data(let freshnessBytes)? = answer[ListField.freshnessJSON] else {
            return XCTFail("no statement that the list is current")
        }
        let freshness = try JSONDecoder().decode(GroupStatusFreshness.self, from: freshnessBytes)
        XCTAssertTrue(freshness.isAbout(list))
        XCTAssertTrue(freshness.signatureIsValid())
        let attested = try XCTUnwrap(freshness.attestedInstant)
        XCTAssertLessThanOrEqual(attested, clock.now)
        XCTAssertLessThan(clock.now.timeIntervalSince(attested), GroupStatusFreshness.reissueInterval)
        let vault = try await vaultState(stage.vault, as: stage.cellOwner)
        XCTAssertEqual(vault[OrganizationVaultCell.StateField.statusSequence], .integer(list.sequence))
        // It names nobody.
        let text = String(decoding: bytes, as: UTF8.self)
        for name in [stage.definition.displayName, "kjetil", stranger.uuid] {
            XCTAssertFalse(text.contains(name), "the list names \(name)")
        }

        // Without a key to prove, nothing.
        let unproven = try await stage.group.get(keypath: GroupEntityContract.statusList, requester: Identity())
        XCTAssertEqual(unproven, .string("denied"))

        // A revocation is on the next list.
        let ada = try await identity("student:ada")
        let credentialID = try await issueRoleThroughTheGroup(stage, to: ada)
        try await revoke(credentialID, in: stage)
        let after = try JSONDecoder().decode(OrganizationRoleStatusList.self, from: try await listBytes(stage))
        XCTAssertGreaterThan(after.sequence, list.sequence)
        XCTAssertEqual(after.revokedCredentialIDs, [credentialID])

        // A stop halts the group's actions, not its list.
        try await requestStop(on: stage.vault, as: stage.nodeOwner, reason: "Stoppet for en prøve av statuslista.")
        let whileStopped = try JSONDecoder().decode(OrganizationRoleStatusList.self, from: try await listBytes(stage))
        XCTAssertEqual(whileStopped, after)
    }

    func testARefusedGroupServesNoListAndTellsOnlyItsFounderWhy() async throws {
        let stage = try await startStage()
        try await rewriteStoredGroupField(
            of: stage.group, "catalogueData", to: Data("ikke en katalog".utf8).base64EncodedString())
        let restarted = try await restartStage(stage).stage
        let stranger = try await identity("stranger:eve")
        await assertGroupError(.notReady(nil), "status.list of a refused group to a stranger") {
            try await self.statusList(restarted, as: stranger)
        }
        await assertGroupError(.notReady(.catalogueInvalid), "status.list of a refused group to its founder") {
            try await self.statusList(restarted, as: restarted.founder)
        }
    }

    // MARK: The mirror

    func testAMirrorOnAnotherNodeFollowsTheGroupsRevocations() async throws {
        let stage = try await startStage()
        let ada = try await identity("student:ada")
        let credentialID = try await issueRoleThroughTheGroup(
            stage, to: ada, validUntil: GroupCredentialStatusCheckTests.farValidUntil)
        let credential = try await credential(credentialID, of: stage, heldBy: ada)
        let relying = CredentialStatusRegistry()
        let reader = try await identity("relying-node:owner")
        let mirror = try GroupStatusMirror(
            trusting: try await trusted(stage), registry: relying, markStore: relyingStore, clock: nodeClock,
            fetch: GroupStatusMirror.cellFetch(resolver: resolver, endpoint: endpoint(stage), requester: reader))

        let unmirrored = try await roleCheck(credential, of: stage, on: relying)
        XCTAssertEqual(unmirrored.decision, .unknown, "the relying node has no list yet")
        let health = await mirror.health()
        XCTAssertEqual(health, .unknown(nil))

        let first = try await mirror.refresh()
        guard case .fresh(let sequence, _) = await mirror.health() else {
            return XCTFail("the mirror is not fresh after a refresh")
        }
        XCTAssertEqual(sequence, first)
        let valid = try await roleCheck(credential, of: stage, on: relying)
        XCTAssertEqual(valid.decision, .valid)
        XCTAssertEqual(valid.sequence, first)

        try await revoke(credentialID, in: stage)
        let beforeRefresh = try await roleCheck(credential, of: stage, on: relying)
        XCTAssertEqual(beforeRefresh.decision, .valid, "the relying node knows only what it fetched")
        let second = try await mirror.refresh()
        XCTAssertGreaterThan(second, first)
        let revoked = try await roleCheck(credential, of: stage, on: relying)
        XCTAssertEqual(revoked.decision, .revoked)
        XCTAssertEqual(revoked.sequence, second)

        // The same list again is the heartbeat: accepted, the sequence held.
        let again = try await mirror.refresh()
        XCTAssertEqual(again, second)

        // The mark was stored before the list was served.
        guard case .found(let anchor) = await relyingStore.load() else {
            return XCTFail("the relying node stored no marks")
        }
        let issuer = try await issuerDID(of: stage)
        XCTAssertEqual(anchor.statusHighWaterMarks[issuer]?.sequence, second)
    }

    func testOnlyTheTrustedGroupsListIsInstalled() async throws {
        let stage = try await startStage()
        let issuerA = try await issuerDID(of: stage)
        let anchorA = stage.definition.anchor
        let custodianA = stage.parties.custodian
        let other = try await secondGroup()
        let issuerB = try IdentityLinkProtocolService.did(for: other.definition.custodianKey)
        let custodianB = other.parties.custodian
        let currentA = try JSONDecoder().decode(OrganizationRoleStatusList.self, from: try await listBytes(stage))
        let nodeClock = self.nodeClock
        let relying = CredentialStatusRegistry()
        let now = ISO8601DateFormatter().string(from: Date())

        func refreshed(
            trusting trusted: GroupTrustedIssuer, _ bytes: Data, freshness: Data? = nil
        ) async throws -> GroupStatusMirrorFailure? {
            let answer = GroupStatusListAnswer(statusListJSON: bytes, freshnessJSON: freshness)
            let mirror = try GroupStatusMirror(
                trusting: trusted, registry: relying, markStore: relyingStore, clock: nodeClock, fetch: { answer })
            do {
                _ = try await mirror.refresh()
                return nil
            } catch let failure as GroupStatusMirrorFailure {
                let health = await mirror.health()
                XCTAssertEqual(health, .unknown(failure))
                return failure
            }
        }
        let trustA = GroupTrustedIssuer(anchor: anchorA, issuerDID: issuerA)

        // B's own list, offered for A.
        let listOfB = try await signed(OrganizationRoleStatusList(
            organizationAnchorID: other.definition.anchor.id, issuerDID: issuerB, sequence: 1,
            issuedAt: now, revokedCredentialIDs: []), by: custodianB)
        let bForA = try await refreshed(trusting: trustA, listOfB)
        XCTAssertEqual(bForA, .wrongIssuer)
        // A list for A's anchor under B's DID, signed by B.
        let aUnderB = try await signed(OrganizationRoleStatusList(
            organizationAnchorID: anchorA.id, issuerDID: issuerB, sequence: currentA.sequence + 1,
            issuedAt: now, revokedCredentialIDs: []), by: custodianB)
        let aUnderBForA = try await refreshed(trusting: trustA, aUnderB)
        XCTAssertEqual(aUnderBForA, .wrongIssuer)
        // A's real list, for a node that trusts A's anchor under B's DID.
        let realAnswer = try await answer(stage)
        let realA = realAnswer.statusListJSON
        let realAUnderB = try await refreshed(
            trusting: GroupTrustedIssuer(anchor: anchorA, issuerDID: issuerB), realA, freshness: realAnswer.freshnessJSON)
        XCTAssertEqual(realAUnderB, .wrongIssuer)
        // A's DID signing a list for B's anchor.
        let bUnderA = try await signed(OrganizationRoleStatusList(
            organizationAnchorID: other.definition.anchor.id, issuerDID: issuerA, sequence: currentA.sequence + 1,
            issuedAt: now, revokedCredentialIDs: []), by: custodianA)
        let bUnderAForA = try await refreshed(trusting: trustA, bUnderA)
        XCTAssertEqual(bUnderAForA, .wrongAnchor)
        // Names A's DID and anchor, signed by B.
        let forged = try await signed(OrganizationRoleStatusList(
            organizationAnchorID: anchorA.id, issuerDID: issuerA, sequence: currentA.sequence + 1,
            issuedAt: now, revokedCredentialIDs: []), by: custodianB)
        let forgedForA = try await refreshed(trusting: trustA, forged, freshness: realAnswer.freshnessJSON)
        XCTAssertEqual(forgedForA, .signatureInvalid)
        // Not a list, and no answer at all.
        let garbage = try await refreshed(trusting: trustA, Data("{\"sequence\":\"many\"}".utf8))
        XCTAssertEqual(garbage, .malformed)
        let failing = try GroupStatusMirror(
            trusting: trustA, registry: relying, markStore: relyingStore,
            fetch: { throw GroupEntityTestFailure(what: "unreachable") })
        do {
            try await failing.refresh()
            XCTFail("a fetch that failed installed something")
        } catch let failure as GroupStatusMirrorFailure {
            XCTAssertEqual(failure, .fetchFailed)
        }

        let holdsA = await relying.hasMirror(issuerDID: issuerA)
        let holdsB = await relying.hasMirror(issuerDID: issuerB)
        XCTAssertFalse(holdsA, "a list that is not A's was installed for A")
        XCTAssertFalse(holdsB, "a list was installed for a group nobody trusts")

        // A's real list, without the group's statement that it is current.
        let unattested = try await refreshed(trusting: trustA, realA)
        XCTAssertEqual(unattested, .freshnessInvalid)
        let stillNone = await relying.hasMirror(issuerDID: issuerA)
        XCTAssertFalse(stillNone)

        // A's real answer, for A, is installed.
        let accepted = try await refreshed(trusting: trustA, realA, freshness: realAnswer.freshnessJSON)
        XCTAssertNil(accepted)
        let installed = await relying.hasMirror(issuerDID: issuerA)
        XCTAssertTrue(installed)
    }

    func testAnOlderListIsRefusedAfterTheRelyingNodeRestarts() async throws {
        let stage = try await startStage()
        let ada = try await identity("student:ada")
        let credentialID = try await issueRoleThroughTheGroup(
            stage, to: ada, validUntil: GroupCredentialStatusCheckTests.farValidUntil)
        let credential = try await credential(credentialID, of: stage, heldBy: ada)
        let older = try await answer(stage)
        try await revoke(credentialID, in: stage)
        let newer = try await answer(stage)
        let trusted = try await trusted(stage)
        let served = ServedAnswer(newer)

        let before = CredentialStatusRegistry()
        let mirror = try GroupStatusMirror(
            trusting: trusted, registry: before, markStore: relyingStore, clock: nodeClock, fetch: { served.answer })
        try await mirror.refresh()
        served.answer = older
        do {
            try await mirror.refresh()
            XCTFail("an older list was taken back")
        } catch let failure as GroupStatusMirrorFailure {
            XCTAssertEqual(failure, .rollback)
        }

        // The relying node restarts: a new registry, the same anchor store.
        let after = CredentialStatusRegistry()
        let restarted = try GroupStatusMirror(
            trusting: trusted, registry: after, markStore: relyingStore, clock: nodeClock, fetch: { served.answer })
        do {
            try await restarted.refresh()
            XCTFail("an older list was accepted after a restart")
        } catch let failure as GroupStatusMirrorFailure {
            XCTAssertEqual(failure, .rollback)
        }
        let health = await restarted.health()
        XCTAssertEqual(health, .unknown(.rollback))
        let unknown = try await roleCheck(credential, of: stage, on: after)
        XCTAssertEqual(unknown.decision, .unknown, "the rolled back list let a revoked role through")

        served.answer = newer
        try await restarted.refresh()
        let revoked = try await roleCheck(credential, of: stage, on: after)
        XCTAssertEqual(revoked.decision, .revoked)
    }

    func testNothingIsInstalledOnMarksTheNodeCannotKeep() async throws {
        let stage = try await startStage()
        let served = try await answer(stage)
        let issuer = try await issuerDID(of: stage)
        let missing = relyingDirectory.appendingPathComponent("not-mounted", isDirectory: true)
        let relying = CredentialStatusRegistry()
        let mirror = try GroupStatusMirror(
            trusting: try await trusted(stage), registry: relying,
            markStore: FileGroupNodeAnchorStore(directory: missing), clock: nodeClock, fetch: { served })
        do {
            try await mirror.refresh()
            XCTFail("a list was installed on marks that were never read")
        } catch let failure as GroupStatusMirrorFailure {
            XCTAssertEqual(failure, .marksUnavailable)
        }
        let held = await relying.hasMirror(issuerDID: issuer)
        XCTAssertFalse(held)

        // Once the store is there, the next refresh reads the marks and
        // installs the list.
        try FileManager.default.createDirectory(at: missing, withIntermediateDirectories: true)
        try await mirror.refresh()
        let installed = await relying.hasMirror(issuerDID: issuer)
        XCTAssertTrue(installed)
    }

    func testAMirrorThatCannotRefreshTurnsUnknown() async throws {
        let stage = try await startStage()
        let ada = try await identity("student:ada")
        let credentialID = try await issueRoleThroughTheGroup(
            stage, to: ada, validUntil: GroupCredentialStatusCheckTests.farValidUntil)
        let credential = try await credential(credentialID, of: stage, heldBy: ada)
        let served = ServedAnswer(try await answer(stage))
        let reachable = ReachableFlag()
        let relying = CredentialStatusRegistry()
        let mirror = try GroupStatusMirror(
            trusting: try await trusted(stage), registry: relying, markStore: relyingStore, clock: nodeClock,
            fetch: {
                guard reachable.isReachable else { throw GroupEntityTestFailure(what: "the group is unreachable") }
                return served.answer
            })
        try await mirror.refresh()
        // Eleven minutes on, and nothing fetched since.
        clock.now = clock.now.addingTimeInterval(CredentialStatusRegistry.defaultMaximumAge + 60)
        let stale = await mirror.health()
        XCTAssertEqual(stale, .unknown(nil))
        let staleCheck = try await roleCheck(credential, of: stage, on: relying)
        XCTAssertEqual(staleCheck.decision, .unknown)

        reachable.isReachable = false
        do {
            try await mirror.refresh()
            XCTFail("an unreachable group refreshed the mirror")
        } catch let failure as GroupStatusMirrorFailure {
            XCTAssertEqual(failure, .fetchFailed)
        }
        let failed = await mirror.health()
        XCTAssertEqual(failed, .unknown(.fetchFailed))
        let failedCheck = try await roleCheck(credential, of: stage, on: relying)
        XCTAssertEqual(failedCheck.decision, .unknown)

        // Reachable again, and the group says now that its list is current.
        reachable.isReachable = true
        served.answer = try await answer(stage)
        try await mirror.refresh()
        guard case .fresh = await mirror.health() else {
            return XCTFail("the mirror did not come back")
        }
        let freshCheck = try await roleCheck(credential, of: stage, on: relying)
        XCTAssertEqual(freshCheck.decision, .valid)
    }

    /// test.ge.status-offline: a role check asks the node's own mirror and
    /// nothing else. The only way to the group is the mirror's fetch; it is
    /// counted, and it fails if it is ever called again. Fifty checks while
    /// the mirror is fresh, and fifty after the window, make no call: the
    /// first are valid, the rest fail closed as `unknown` (never `revoked`
    /// or a missing role), and the count stays at the one refresh.
    func testARoleCheckMakesNoCallToTheGroup() async throws {
        let stage = try await startStage()
        let ada = try await identity("student:ada")
        let credentialID = try await issueRoleThroughTheGroup(
            stage, to: ada, validUntil: GroupCredentialStatusCheckTests.farValidUntil)
        let credential = try await credential(credentialID, of: stage, heldBy: ada)
        // Read from the group once, before it goes away: the issuer and the
        // one answer the mirror is given.
        let issuer = try await issuerDID(of: stage)
        let served = ServedAnswer(try await answer(stage))
        let calls = FetchCount()
        let relying = CredentialStatusRegistry()
        let mirror = try GroupStatusMirror(
            trusting: GroupTrustedIssuer(anchor: stage.definition.anchor, issuerDID: issuer),
            registry: relying, markStore: relyingStore, clock: nodeClock,
            fetch: {
                calls.increment()
                return served.answer
            })
        try await mirror.refresh()
        XCTAssertEqual(calls.value, 1)

        // The group goes away: neither of its cells is on the node's
        // resolver, and the process resolver has no cell at all.
        await resolver.unregisterEmitCell(uuid: stage.group.uuid)
        await resolver.unregisterEmitCell(uuid: stage.vault.uuid)
        let groupAfter = await liveGroup(stage.definition)
        let vaultAfter = await liveVault(stage.definition)
        XCTAssertNil(groupAfter, "the premise: the group cell is gone from the resolver")
        XCTAssertNil(vaultAfter, "the premise: the vault cell is gone from the resolver")
        let previousResolver = CellBase.defaultCellResolver
        defer { CellBase.defaultCellResolver = previousResolver }
        CellBase.defaultCellResolver = MockCellResolver()

        func check() async -> GroupCredentialStatus {
            await GroupCredentialStatusCheck.check(
                credential, anchor: stage.definition.anchor, issuerDID: issuer, registry: relying, now: clock.now)
        }
        for _ in 0..<50 {
            let decision = await check().decision
            XCTAssertEqual(decision, .valid, "a check on a fresh mirror needed the group")
        }
        clock.now = clock.now.addingTimeInterval(CredentialStatusRegistry.defaultMaximumAge + 1)
        for _ in 0..<50 {
            let decision = await check().decision
            XCTAssertEqual(decision, .unknown, "a stale mirror fails closed with its own reason")
        }
        XCTAssertEqual(calls.value, 1, "a check fetched through the mirror")
    }

    func testAReplayedAnswerGoesStaleAndDoesNotHideARevocation() async throws {
        let stage = try await startStage()
        let ada = try await identity("student:ada")
        let credentialID = try await issueRoleThroughTheGroup(
            stage, to: ada, validUntil: GroupCredentialStatusCheckTests.farValidUntil)
        let credential = try await credential(credentialID, of: stage, heldBy: ada)
        // Whoever answers the relying node's fetch keeps the answer it saw
        // first, and hands on nothing newer.
        let replayed = try await answer(stage)
        let start = try XCTUnwrap(try JSONDecoder().decode(
            GroupStatusFreshness.self, from: try XCTUnwrap(replayed.freshnessJSON)).attestedInstant)
        let relay = ServedAnswer(replayed)
        let relying = CredentialStatusRegistry()
        let mirror = try GroupStatusMirror(
            trusting: try await trusted(stage), registry: relying, markStore: relyingStore, clock: nodeClock,
            fetch: { relay.answer })
        let first = try await mirror.refresh()
        let valid = try await roleCheck(credential, of: stage, on: relying)
        XCTAssertEqual(valid.decision, .valid)

        // The owners revoke Ada's role; the relay keeps the old answer.
        try await revoke(credentialID, in: stage)
        // Close to the end of the window the old answer is still taken, and
        // the mirror's age is counted from the group's statement, not from
        // the fetch: it is no younger for having been fetched again.
        clock.now = start.addingTimeInterval(CredentialStatusRegistry.defaultMaximumAge - 10)
        let again = try await mirror.refresh()
        XCTAssertEqual(again, first)
        guard case .fresh(_, let age) = await mirror.health() else {
            return XCTFail("the mirror is not fresh inside the window")
        }
        XCTAssertEqual(age, CredentialStatusRegistry.defaultMaximumAge - 10, accuracy: 0.001)
        clock.now = start.addingTimeInterval(CredentialStatusRegistry.defaultMaximumAge + 1)
        let expired = try await roleCheck(credential, of: stage, on: relying)
        XCTAssertEqual(expired.decision, .unknown, "a replayed answer kept the mirror fresh past the window")

        // Past the window the old answer is refused, and nothing is renewed.
        do {
            try await mirror.refresh()
            XCTFail("a replayed answer refreshed the mirror past the window")
        } catch let failure as GroupStatusMirrorFailure {
            XCTAssertEqual(failure, .stale)
        }
        let health = await mirror.health()
        XCTAssertEqual(health, .unknown(.stale))
        let afterReplay = try await roleCheck(credential, of: stage, on: relying)
        XCTAssertEqual(afterReplay.decision, .unknown)

        // The group's own answer now carries the revocation, and a statement
        // dated now.
        relay.answer = try await answer(stage)
        let current = try await mirror.refresh()
        XCTAssertGreaterThan(current, first)
        let revoked = try await roleCheck(credential, of: stage, on: relying)
        XCTAssertEqual(revoked.decision, .revoked)
    }

    func testOnlyTheGroupsOwnStatementForThisListMakesItFresh() async throws {
        let stage = try await startStage()
        let start = clock.now
        let issuer = try await issuerDID(of: stage)
        let older = try await answer(stage)
        let olderList = try JSONDecoder().decode(OrganizationRoleStatusList.self, from: older.statusListJSON)
        let ada = try await identity("student:ada")
        let credentialID = try await issueRoleThroughTheGroup(stage, to: ada)
        try await revoke(credentialID, in: stage)
        let newer = try await answer(stage)
        let other = try await secondGroup()
        let nodeClock = self.nodeClock

        func refreshed(_ answer: GroupStatusListAnswer) async throws -> GroupStatusMirrorFailure? {
            let mirror = try GroupStatusMirror(
                trusting: try await trusted(stage), registry: CredentialStatusRegistry(), markStore: relyingStore,
                clock: nodeClock, fetch: { answer })
            do {
                try await mirror.refresh()
                return nil
            } catch let failure as GroupStatusMirrorFailure {
                return failure
            }
        }
        func signedStatement(
            about list: OrganizationRoleStatusList, at instant: Date, by signer: Identity
        ) async throws -> Data {
            var statement = try GroupStatusFreshness(current: list, at: instant)
            statement.signature = try await signer.sign(data: try statement.canonicalPayloadData())
            return try JSONEncoder().encode(statement)
        }

        // The newer statement beside the older list: not about this list.
        let mixed = try await refreshed(GroupStatusListAnswer(
            statusListJSON: older.statusListJSON, freshnessJSON: newer.freshnessJSON))
        XCTAssertEqual(mixed, .freshnessInvalid)
        // A statement about the list, signed by another group's key.
        let foreign = try await refreshed(GroupStatusListAnswer(
            statusListJSON: older.statusListJSON,
            freshnessJSON: try await signedStatement(about: olderList, at: start, by: other.parties.custodian)))
        XCTAssertEqual(foreign, .freshnessInvalid)
        // Not a statement at all.
        let garbage = try await refreshed(GroupStatusListAnswer(
            statusListJSON: older.statusListJSON, freshnessJSON: Data("{}".utf8)))
        XCTAssertEqual(garbage, .freshnessInvalid)
        // The group's own key, dated an hour ahead of this node's clock: a
        // statement no clock difference explains.
        let ahead = try await refreshed(GroupStatusListAnswer(
            statusListJSON: older.statusListJSON,
            freshnessJSON: try await signedStatement(
                about: olderList, at: start.addingTimeInterval(3600), by: stage.parties.custodian)))
        XCTAssertEqual(ahead, .freshnessInvalid)
        // Its statement re-labelled for another sequence no longer verifies.
        var relabelled = try JSONDecoder().decode(GroupStatusFreshness.self, from: try XCTUnwrap(older.freshnessJSON))
        relabelled.sequence += 1
        XCTAssertFalse(relabelled.signatureIsValid())
        XCTAssertEqual(relabelled.statusListHash, try olderList.payloadHash().base64EncodedString())

        // The vault signs a new statement as its clock moves, at most once
        // a minute, and the newest list's own.
        let newerList = try JSONDecoder().decode(OrganizationRoleStatusList.self, from: newer.statusListJSON)
        let newerStatement = try JSONDecoder().decode(GroupStatusFreshness.self, from: try XCTUnwrap(newer.freshnessJSON))
        XCTAssertTrue(newerStatement.isAbout(newerList))
        XCTAssertEqual(newerStatement.issuerDID, issuer)
        let signedAt = try XCTUnwrap(newerStatement.attestedInstant)
        clock.now = signedAt.addingTimeInterval(30)
        let sameMinuteBytes = try await answer(stage).freshnessJSON
        let sameMinute = try JSONDecoder().decode(GroupStatusFreshness.self, from: try XCTUnwrap(sameMinuteBytes))
        XCTAssertEqual(sameMinute, newerStatement)
        clock.now = signedAt.addingTimeInterval(GroupStatusFreshness.reissueInterval + 1)
        let nextMinuteBytes = try await answer(stage).freshnessJSON
        let nextMinute = try JSONDecoder().decode(GroupStatusFreshness.self, from: try XCTUnwrap(nextMinuteBytes))
        XCTAssertEqual(nextMinute.attestedInstant, clock.now)
        XCTAssertTrue(nextMinute.isAbout(newerList))
        XCTAssertTrue(nextMinute.signatureIsValid())
    }

    func testTheRefreshIntervalIsWellInsideTheWindow() async throws {
        let anchor = try GroupAnchor(slug: "window-check")
        let custodian = try await identity("custodian:window-check")
        let issuer = try IdentityLinkProtocolService.did(for: try descriptor(custodian))
        let trusted = GroupTrustedIssuer(anchor: anchor, issuerDID: issuer)
        func make(_ interval: TimeInterval, maximumAge: TimeInterval = CredentialStatusRegistry.defaultMaximumAge) throws {
            _ = try GroupStatusMirror(
                trusting: trusted, registry: CredentialStatusRegistry(), markStore: relyingStore,
                refreshInterval: interval, maximumAge: maximumAge,
                fetch: { GroupStatusListAnswer(statusListJSON: Data(), freshnessJSON: nil) })
        }
        XCTAssertEqual(GroupStatusMirror.defaultRefreshInterval * 5, CredentialStatusRegistry.defaultMaximumAge)
        XCTAssertNoThrow(try make(GroupStatusMirror.defaultRefreshInterval))
        XCTAssertNoThrow(try make(300))
        for interval in [301, 600, 0, -1, .infinity, .nan] as [TimeInterval] {
            XCTAssertThrowsError(try make(interval), "\(interval)") {
                XCTAssertEqual($0 as? GroupStatusMirrorConfigurationError, .refreshIntervalTooLong)
            }
        }
        XCTAssertThrowsError(try make(120, maximumAge: 200))
        for did in ["did:web:example.org", "did:key:not-a-key", ""] {
            XCTAssertThrowsError(try GroupStatusMirror(
                trusting: GroupTrustedIssuer(anchor: anchor, issuerDID: did), markStore: relyingStore,
                fetch: { GroupStatusListAnswer(statusListJSON: Data(), freshnessJSON: nil) }), did) {
                XCTAssertEqual($0 as? GroupStatusMirrorConfigurationError, .issuerNotADIDKey)
            }
        }
    }

    func testTheMirrorKeepsRefreshingOnItsOwn() async throws {
        let stage = try await startStage()
        let ada = try await identity("student:ada")
        let credentialID = try await issueRoleThroughTheGroup(
            stage, to: ada, validUntil: GroupCredentialStatusCheckTests.farValidUntil)
        let credential = try await credential(credentialID, of: stage, heldBy: ada)
        let reader = try await identity("relying-node:owner")
        let relying = CredentialStatusRegistry()
        let mirror = try GroupStatusMirror(
            trusting: try await trusted(stage), registry: relying, markStore: relyingStore,
            refreshInterval: 0.05, maximumAge: 1, clock: nodeClock,
            fetch: GroupStatusMirror.cellFetch(resolver: resolver, endpoint: endpoint(stage), requester: reader))
        await mirror.start()
        await mirror.start()
        let issuer = try await issuerDID(of: stage)
        let anchor = stage.definition.anchor
        let clock = self.clock!
        try await withTimeout(seconds: 20, "the mirror never fetched") {
            while await GroupCredentialStatusCheck.check(
                credential, anchor: anchor, issuerDID: issuer, registry: relying, now: clock.now,
                maximumAge: 1).decision != .valid {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        try await revoke(credentialID, in: stage)
        try await withTimeout(seconds: 20, "the mirror never saw the revocation") {
            while await GroupCredentialStatusCheck.check(
                credential, anchor: anchor, issuerDID: issuer, registry: relying, now: clock.now,
                maximumAge: 1).decision != .revoked {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        await mirror.stop()
    }

    func testTheHostMakesAMirrorForItsNode() async throws {
        let stage = try await startStage()
        let mirror = try host.statusMirror(of: try await trusted(stage), from: endpoint(stage))
        XCTAssertEqual(mirror.refreshInterval, GroupStatusMirror.defaultRefreshInterval)
        let sequence = try await mirror.refresh()
        let current = try JSONDecoder().decode(OrganizationRoleStatusList.self, from: try await listBytes(stage))
        XCTAssertEqual(sequence, current.sequence)
        guard case .fresh(let held, _) = await mirror.health() else {
            return XCTFail("the host's mirror is not fresh")
        }
        XCTAssertEqual(held, current.sequence)
        // A group that is not at that endpoint is not mirrored.
        let other = try await secondGroup()
        let wrong = try host.statusMirror(
            of: GroupTrustedIssuer(
                anchor: other.definition.anchor,
                issuerDID: try IdentityLinkProtocolService.did(for: other.definition.custodianKey)),
            from: endpoint(stage))
        do {
            try await wrong.refresh()
            XCTFail("another group's list was mirrored for it")
        } catch let failure as GroupStatusMirrorFailure {
            XCTAssertEqual(failure, .wrongIssuer)
        }
    }
}

private final class ServedAnswer: @unchecked Sendable {
    private let lock = NSLock()
    private var held: GroupStatusListAnswer
    init(_ answer: GroupStatusListAnswer) { held = answer }
    var answer: GroupStatusListAnswer {
        get { lock.lock(); defer { lock.unlock() }; return held }
        set { lock.lock(); held = newValue; lock.unlock() }
    }
}

private final class ReachableFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = true
    var isReachable: Bool {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); value = newValue; lock.unlock() }
    }
}

private final class FetchCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}
