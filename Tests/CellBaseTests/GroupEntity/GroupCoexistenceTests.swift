// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
import CellBaseTestSupport
@_spi(Testing) @_spi(CellRuntimeRecovery) @testable import CellBase

// Many groups on one host (design §4 "Isolation", G7). Another group on the
// node cannot read, sign for, refuse or starve a group.
//   one refused, one ready                   testTwoGroupsOnOneHostAndOneRefusedLeavesTheOtherServing
//   what two groups may not share            testDefinitionsThatMayNotShareANodeFailStartBeforeAnythingIsRegistered
//   one host per resolver                    testASecondHostOnTheResolverIsRefusedAndTheFirstKeepsServing
//   A's status list under B's DID            testAStatusListForOneGroupUnderAnothersDIDIsNotThatGroupsList
//   two hosts in one process                 testTwoHostsInOneProcessStartEachWithItsOwnNodeAnchor
//   a throwing start registers none of it    testAStartThatFailsOnTheTableRegistersNoGroupOfThatStart
final class GroupCoexistenceTests: GroupHostStartTestCase {

    /// The second group founded through its own group cell on the current
    /// node.
    private func foundSecond(_ second: (parties: Parties, definition: GroupDefinition)) async throws -> GroupStage {
        let stage = try await stageOnCurrentNode(
            parties: second.parties, definition: second.definition, verifier: freshAuthVerifier as? StubFreshAuthVerifier)
        try await createGroupThroughTheGroupCell(stage)
        return stage
    }

    func testTwoGroupsOnOneHostAndOneRefusedLeavesTheOtherServing() async throws {
        let first = try await startStage()
        let secondGroup = try await self.secondGroup()
        let both = [first.definition, secondGroup.definition]
        var report = try await startNode(both)
        XCTAssertEqual(report.status(of: first.definition.anchor), .ready)
        XCTAssertEqual(report.status(of: secondGroup.definition.anchor), .awaitingGenesis)
        let second = try await foundSecond(secondGroup)
        XCTAssertNotEqual(second.vault.uuid, first.vault.uuid)
        let firstDID = try await issuerDID(of: try await stageOnCurrentNode(
            parties: first.parties, definition: first.definition, verifier: first.verifier))
        let secondDID = try await issuerDID(of: second)
        XCTAssertNotEqual(firstDID, secondDID, "each group signs with its own key")

        // Someone with the disk damages the second group's vault file.
        try storage.flipByte(uuid: second.vault.uuid, at: 40)
        let damaged = try XCTUnwrap(storage.storedBytes(uuid: second.vault.uuid))
        let secondGroupBytes = try XCTUnwrap(storage.storedBytes(uuid: second.group.uuid))
        report = try await startNode(both)
        XCTAssertEqual(report.status(of: secondGroup.definition.anchor), .refused(.cellStorageUnavailable))
        XCTAssertEqual(report.status(of: first.definition.anchor), .ready)
        XCTAssertNil(report.ledgerRefusal)

        // The first group works as before: a role is proposed, approved and
        // signed by its own vault.
        let restarted = try await stageOnCurrentNode(
            parties: first.parties, definition: first.definition, verifier: first.verifier)
        let ada = try await identity("student:ada")
        let credentialID = try await issueRoleThroughTheGroup(restarted, to: ada)
        let status = await CredentialStatusRegistry.shared.status(issuerDID: firstDID, credentialID: credentialID)
        XCTAssertEqual(status, .valid)
        // The damaged group's files are left as they were found, and it
        // stays refused while the other serves.
        XCTAssertEqual(storage.storedBytes(uuid: second.vault.uuid), damaged, "the damaged file was rewritten")
        XCTAssertEqual(storage.storedBytes(uuid: second.group.uuid), secondGroupBytes)
        let secondStatus = await host.status(of: secondGroup.definition.anchor)
        XCTAssertEqual(secondStatus, report.status(of: secondGroup.definition.anchor))
    }

    func testDefinitionsThatMayNotShareANodeFailStartBeforeAnythingIsRegistered() async throws {
        let parties = try await makeParties()
        let fixture = try groupDefinition(parties)
        let second = try await secondGroup()
        var cases: [(String, GroupDefinition)] = []

        var draft = second.definition.draft
        draft.displayName = fixture.displayName.uppercased()
        cases.append(("a display name that folds to the other's", try GroupDefinition(validating: draft)))
        draft = second.definition.draft
        draft.names = try GroupNames(validatingGroup: FixtureGroup.cellName.lowercased(), vault: "SecondVault")
        cases.append(("the other's group cell name", try GroupDefinition(validating: draft)))
        draft = second.definition.draft
        draft.cellOwnerKey = fixture.cellOwnerKey
        cases.append(("the other's cell owner key", try GroupDefinition(validating: draft)))
        draft = second.definition.draft
        draft.custodianKey = fixture.custodianKey
        cases.append(("the other's custodian key", try GroupDefinition(validating: draft)))
        draft = second.definition.draft
        draft.founders = [fixture.cellOwnerKey]
        cases.append(("the other's cell owner as a founder", try GroupDefinition(validating: draft)))

        for (what, clash) in cases {
            let error = try await startNodeFailing([fixture, clash])
            XCTAssertEqual(error, .definitionsConflict(fixture.anchor, clash.anchor), what)
            XCTAssertNil(host.entry(for: fixture.anchor), what)
            let resolved = await resolvedNames([fixture.names.group, fixture.names.vault, clash.names.vault])
            XCTAssertEqual(resolved, [], what)
            XCTAssertNil(directoryCellUUID, "\(what): the ledger was opened")
        }
        let report = try await startNode([fixture, second.definition])
        XCTAssertEqual(report.groups.map(\.anchor), [fixture.anchor, second.definition.anchor])
        XCTAssertEqual(report.status(of: fixture.anchor), .awaitingGenesis)
        XCTAssertEqual(report.status(of: second.definition.anchor), .awaitingGenesis)
    }

    func testASecondHostOnTheResolverIsRefusedAndTheFirstKeepsServing() async throws {
        let stage = try await startStage()
        let otherAnchors = try await secondGroup()
        do {
            _ = try await GroupEntityHost(
                testing: resolver, identityVault: vault, nodeOwner: nodeOwner,
                adapters: makeAdapters(custody: GroupTestCustody(vault: vault)), clock: clock)
            XCTFail("a second host was attached to the resolver")
        } catch let refused as GroupEntityRefused {
            XCTAssertEqual(refused.code, .hostAlreadyAttached)
        }
        // The first host still starts groups, and its group still serves.
        let report = try await host.start(declared: [stage.definition, otherAnchors.definition])
        XCTAssertEqual(report.status(of: stage.definition.anchor), .ready)
        XCTAssertEqual(report.status(of: otherAnchors.definition.anchor), .awaitingGenesis)
        let ada = try await identity("student:ada")
        _ = try await issueRoleThroughTheGroup(stage, to: ada)
    }

    func testAStatusListForOneGroupUnderAnothersDIDIsNotThatGroupsList() async throws {
        let first = try await startStage()
        let secondGroup = try await self.secondGroup()
        try await startNode([first.definition, secondGroup.definition])
        let second = try await foundSecond(secondGroup)
        let a = try await stageOnCurrentNode(parties: first.parties, definition: first.definition, verifier: first.verifier)
        let ada = try await identity("student:ada")
        let grace = try await identity("student:grace")
        let adaCredentialID = try await issueRoleThroughTheGroup(a, to: ada)
        let graceCredentialID = try await issueRoleThroughTheGroup(second, to: grace, role: "k8n2b5m1c4x7")
        let aDID = try await issuerDID(of: a)
        let bDID = try await issuerDID(of: second)
        let adaCredential = try await credential(adaCredentialID, of: a, heldBy: ada)
        let graceCredential = try await credential(graceCredentialID, of: second, heldBy: grace)
        let registry = CredentialStatusRegistry.shared
        var checked = await GroupCredentialStatusCheck.check(adaCredential, anchor: first.definition.anchor, issuerDID: aDID)
        XCTAssertEqual(checked.decision, .valid)
        let aSequence = try XCTUnwrap(checked.sequence)

        // The second group's key signs a list that names the first group and
        // revokes the first group's credential.
        func forged(anchor: GroupAnchor, issuerDID: String, sequence: Int) async throws -> OrganizationRoleStatusList {
            var list = OrganizationRoleStatusList(
                organizationAnchorID: anchor.id, issuerDID: issuerDID, sequence: sequence,
                issuedAt: ISO8601DateFormatter().string(from: clock.now),
                revokedCredentialIDs: [adaCredentialID])
            list.signature = try await secondGroup.parties.custodian.sign(data: try list.canonicalPayloadData())
            return list
        }
        // Under the first group's DID it does not verify, and is refused.
        let underA = try await forged(anchor: first.definition.anchor, issuerDID: aDID, sequence: aSequence + 10)
        do {
            try await registry.accept(underA)
            XCTFail("a list under the first group's DID, signed by another key, was taken")
        } catch let error as CredentialStatusMirrorError {
            XCTAssertEqual(error, .signatureInvalid)
        }
        // Under its own DID it verifies, and is mirrored for that DID only.
        let underB = try await forged(anchor: first.definition.anchor, issuerDID: bDID, sequence: 1000)
        try await registry.accept(underB)

        // The first group's credential is checked against the first group's
        // list: still valid, at the same sequence.
        checked = await GroupCredentialStatusCheck.check(adaCredential, anchor: first.definition.anchor, issuerDID: aDID)
        XCTAssertEqual(checked.decision, .valid)
        XCTAssertEqual(checked.sequence, aSequence)
        // Asked under the second group's DID, the first group's credential
        // is not that issuer's.
        checked = await GroupCredentialStatusCheck.check(adaCredential, anchor: first.definition.anchor, issuerDID: bDID)
        XCTAssertEqual(checked.decision, .issuerMismatch)
        // The second group's mirror now holds a list that names the first
        // group: a consumer of the second group is told so, never "valid".
        checked = await GroupCredentialStatusCheck.check(graceCredential, anchor: second.definition.anchor, issuerDID: bDID)
        XCTAssertEqual(checked.decision, .anchorMismatch)
        XCTAssertEqual(checked.sequence, 1000)
    }

    func testTwoHostsInOneProcessStartEachWithItsOwnNodeAnchor() async throws {
        let stage = try await startStage()
        let anchorFile = anchorDirectory.appendingPathComponent(FileGroupNodeAnchorStore.fileName)

        // A second node in the same process: its own storage, its own
        // resolver, its own node anchor directory, its own group.
        let otherDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("group-host-second-node-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: otherDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: otherDirectory) }
        let otherStorage = InMemoryCellStorage()
        let otherResolver = CellResolver.makeIsolatedForTesting()
        otherResolver.tcUtility = TypedCellUtility(storage: otherStorage)
        let base = makeAdapters(custody: GroupTestCustody(vault: vault))
        let otherAdapters = GroupHostAdapters(
            freshAuth: base.freshAuth, recipients: base.recipients, custody: base.custody,
            nodeAnchor: FileGroupNodeAnchorStore(directory: otherDirectory),
            ledgerAnchoring: base.ledgerAnchoring, creation: base.creation, delivery: base.delivery)
        let otherHost = try await GroupEntityHost(
            testing: otherResolver, identityVault: vault, nodeOwner: nodeOwner, adapters: otherAdapters, clock: clock)
        let second = try await secondGroup()
        let otherReport = try await otherHost.start(declared: [second.definition])
        XCTAssertNil(otherReport.ledgerRefusal)
        XCTAssertEqual(otherReport.status(of: second.definition.anchor), .awaitingGenesis)

        // The first host serves on. A status list it raises is saved to
        // both nodes' anchors before it is installed: the process has one
        // mirror, and neither node's marks fall behind it.
        let ada = try await identity("student:ada")
        let credentialID = try await issueRoleThroughTheGroup(stage, to: ada)
        let did = try await issuerDID(of: stage)
        let status = await CredentialStatusRegistry.shared.status(issuerDID: did, credentialID: credentialID)
        XCTAssertEqual(status, .valid)
        let marks = await CredentialStatusRegistry.shared.highWaterMarkRecords()
        let mark = try XCTUnwrap(marks[did])
        for store in [anchorStore, FileGroupNodeAnchorStore(directory: otherDirectory)] {
            guard case .found(let held) = await store.load() else { return XCTFail("no anchor in \(store.anchorIdentity)") }
            XCTAssertEqual(held.statusHighWaterMarks[did], mark)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: anchorFile.path))
        _ = otherHost

        // A registry bound for its life to another store is not taken over
        // by a host: that start fails before any group is looked at.
        await GroupStatusHighWaterMarks.resetBindingsForTesting(CredentialStatusRegistry.shared)
        let elsewhere = FileManager.default.temporaryDirectory
            .appendingPathComponent("group-host-elsewhere-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: elsewhere) }
        try await GroupStatusHighWaterMarks.bind(
            CredentialStatusRegistry.shared, to: FileGroupNodeAnchorStore(directory: elsewhere))
        // A host of this process, not a restart: a new process would start
        // with a registry bound to nothing.
        let sameProcess = try await GroupEntityHost(
            testing: IsolatedGroupTestNode.makeIsolatedResolver(on: storage),
            identityVault: vault,
            nodeOwner: nodeOwner,
            adapters: makeAdapters(custody: GroupTestCustody(vault: vault)),
            clock: node.clock)
        do {
            _ = try await sameProcess.start(declared: [stage.definition])
            XCTFail("the start went through")
        } catch let error as GroupStartError {
            XCTAssertEqual(error, .statusRegistryBoundElsewhere)
        }
        XCTAssertNil(sameProcess.entry(for: stage.definition.anchor))
    }

    func testAStartThatFailsOnTheTableRegistersNoGroupOfThatStart() async throws {
        let stage = try await startStage()
        let early = try await secondGroup(slug: "early-group", displayName: "Early group")
        let other = try await secondGroup(slug: "late-group", displayName: "Late group")
        var cases: [(String, GroupDefinition)] = []
        var draft = other.definition.draft
        draft.displayName = stage.definition.displayName.uppercased()
        cases.append(("a display name that folds to a running group's", try GroupDefinition(validating: draft)))
        draft = other.definition.draft
        draft.names = try GroupNames(validatingGroup: "LateGroupCell", vault: stage.definition.names.vault.lowercased())
        cases.append(("a running group's vault name", try GroupDefinition(validating: draft)))

        for (what, clash) in cases {
            // Same host, same process: the fixture group runs, and a later
            // start offers a new group first and then one that clashes with
            // the running one, not with anything else in this start.
            XCTAssertNil(GroupDefinition.firstConflict(in: [early.definition, clash]), what)
            let ledger = try currentLedger()
            let stored = storage.snapshot()
            do {
                _ = try await host.start(declared: [early.definition, clash])
                XCTFail("\(what): the start went through")
            } catch let error as GroupStartError {
                guard case .group(let anchor, _) = error else { return XCTFail("\(what): \(error)") }
                XCTAssertEqual(anchor, clash.anchor, what)
            }
            XCTAssertNil(host.entry(for: early.definition.anchor), "\(what): the first group was registered")
            let resolved = await resolvedNames([early.definition.names.group, early.definition.names.vault])
            XCTAssertEqual(resolved, [], what)
            XCTAssertEqual(try currentLedger(), ledger, "\(what): the ledger was written")
            XCTAssertEqual(storage.snapshot(), stored, "\(what): a cell was stored")
            let running = await host.status(of: stage.definition.anchor)
            XCTAssertEqual(running, .ready, what)
        }
    }
}
