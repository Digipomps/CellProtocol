// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
import CellBaseTestSupport
@_spi(Testing) @_spi(CellRuntimeRecovery) @testable import CellBase

// Strict Explore. With `exploreContractEnforcementMode = .strict` a handler
// whose key has no explicit Explore contract is never installed, so a cell
// that forgot to declare a key loses it. Both cells of a group are run that
// way from founding through a restart: every key they answer on is
// declared, every declared key answers, and the group works.
//   every key declared, founding to restart  testEveryKeyOfBothCellsIsDeclaredAndTheGroupWorksUnderStrictExplore
final class GroupStrictExploreTests: GroupHostStartTestCase {
    private var previousExploreMode: CellBase.ExploreContractEnforcementMode = .permissive

    override func setUp() async throws {
        previousExploreMode = CellBase.exploreContractEnforcementMode
        CellBase.exploreContractEnforcementMode = .strict
        try await super.setUp()
    }

    override func tearDown() async throws {
        try await super.tearDown()
        CellBase.exploreContractEnforcementMode = previousExploreMode
    }

    private var groupOperations: Set<String> {
        Set(
            (GroupEntityContract.openKeys + GroupEntityContract.readKeys).map { "get:\($0)" }
                + GroupEntityContract.writeKeys.map { "set:\($0)" }
        )
    }

    private var vaultOperations: Set<String> {
        Set(
            OrganizationVaultCellContract.ownerOnlyReads.map { "get:\($0)" }
                + OrganizationVaultCellContract.ownerOnlyMutations.map { "set:\($0)" }
                + [
                    "get:\(OrganizationVaultCellContract.operatorAdmission)",
                    "get:\(OrganizationVaultCellContract.operateState)",
                    "set:\(OrganizationVaultCellContract.operateStop)",
                    "set:\(OrganizationVaultCellContract.operateResume)",
                ]
        )
    }

    /// The handlers `cell` has installed are exactly the operations its
    /// Explore manifest declares, which are exactly `expected`, and no setup
    /// was refused.
    private func assertEveryKeyDeclared(
        _ cell: GeneralCell,
        _ expected: Set<String>,
        requester: Identity,
        _ what: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        XCTAssertEqual(CellBase.exploreContractEnforcementMode, .strict, file: file, line: line)
        let audit = await cell.registeredKeypathAudit()
        guard case .object(let object) = audit else {
            return XCTFail("\(what): the audit is not an object", file: file, line: line)
        }
        XCTAssertEqual(object["declaredOnly"], .list([]), "\(what): declared, not answered", file: file, line: line)
        XCTAssertEqual(object["interceptOnly"], .list([]), "\(what): answered, not declared", file: file, line: line)
        XCTAssertEqual(object["refused"], .list([]), "\(what): setup refused", file: file, line: line)
        XCTAssertEqual(object["ok"], .bool(true), "\(what)", file: file, line: line)
        XCTAssertEqual(object["consistent"], .integer(expected.count), "\(what): answered keys", file: file, line: line)
        let manifest = try await cell.exploreManifest(requester: requester)
        let declared = Set(manifest.operations.map { "\($0.method):\($0.key)" })
        XCTAssertEqual(declared, expected, "\(what): the declared operations", file: file, line: line)
        XCTAssertTrue(manifest.operations.allSatisfy { $0.returnType != "unknown" }, "\(what)", file: file, line: line)
    }

    func testEveryKeyOfBothCellsIsDeclaredAndTheGroupWorksUnderStrictExplore() async throws {
        // Founded through the group cell under strict Explore:
        // genesis.seal, genesis.create, admission and the vault's genesis.
        let stage = try await startStage()
        try await assertEveryKeyDeclared(stage.group, groupOperations, requester: stage.cellOwner, "new group cell")
        try await assertEveryKeyDeclared(stage.vault, vaultOperations, requester: stage.cellOwner, "new vault cell")

        // A role: proposal.create, proposal.challenge, proposal.approve, and
        // the vault's propose and sign.
        let ada = try await identity("student:ada")
        let credentialID = try await issueRoleThroughTheGroup(stage, to: ada)
        let held = try await credential(credentialID, of: stage, heldBy: ada)
        XCTAssertEqual(held.id, credentialID)
        let identityValue = try await stage.group.get(keypath: GroupEntityContract.describeIdentity, requester: ada)
        guard case .object = identityValue else {
            return XCTFail("identity.describe answered \(identityValue)")
        }
        let log = try await groupLog(stage.group, as: stage.founder)
        XCTAssertFalse(log.isEmpty)
        let ledger = try await vaultLedger(stage.vault, as: stage.cellOwner)
        XCTAssertFalse(ledger.isEmpty)

        // The wrapper keys a surface sends: a new role built field by field.
        for (key, value) in [
            (GroupEntityContract.roleNew, ValueType.object([:])),
            (GroupEntityContract.newRoleRoleSet, .string("student")),
            (GroupEntityContract.newRoleValidUntilSet, .string("30.06.2027")),
            (GroupEntityContract.newRoleCancel, .object([:])),
        ] {
            let answer = try await stage.group.set(keypath: key, value: value, requester: stage.founder)
            guard case .object? = answer else {
                return XCTFail("\(key) answered \(String(describing: answer))")
            }
        }

        // The operator keys of the vault, through the operator control.
        let control = GroupOperatorControl(host: host)
        let operatorState = try await control.state(of: stage.definition.anchor, as: stage.nodeOwner)
        XCTAssertFalse(operatorState.stopped)

        // A new process decodes both cells from storage under strict
        // Explore, and they answer on every key again.
        let (restarted, report) = try await restartStage(stage)
        XCTAssertEqual(report.status(of: stage.definition.anchor), .ready)
        XCTAssertFalse(restarted.group === stage.group)
        try await assertEveryKeyDeclared(restarted.group, groupOperations, requester: stage.cellOwner, "restored group cell")
        try await assertEveryKeyDeclared(restarted.vault, vaultOperations, requester: stage.cellOwner, "restored vault cell")
        let admitted = await admit(stage.founder, to: restarted.group)
        XCTAssertEqual(admitted, .signed)
        let state = try await groupState(restarted.group, as: stage.founder)
        XCTAssertEqual(state[GroupState.phase], .string("ready"))
        let kari = try await identity("student:kari")
        _ = try await issueRoleThroughTheGroup(restarted, to: kari)
        let stopped = try await GroupOperatorControl(host: host)
            .stop(stage.definition.anchor, reason: "Strict Explore stop check", as: restarted.nodeOwner)
        XCTAssertTrue(stopped.stopped)
        let resumed = try await GroupOperatorControl(host: host).resume(stage.definition.anchor, as: restarted.nodeOwner)
        XCTAssertFalse(resumed.stopped)
    }
}
