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
        report = try await startNode(both)
        guard case .refused? = report.status(of: secondGroup.definition.anchor) else {
            return XCTFail("the damaged group was not refused: \(String(describing: report.status(of: secondGroup.definition.anchor)))")
        }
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
        // The damaged group's file is left as it was found.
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
        let graceCredentialID = try await issueRoleThroughTheGroup(second, to: grace, role: "member")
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
}
