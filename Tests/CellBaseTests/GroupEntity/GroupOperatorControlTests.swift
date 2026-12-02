// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
import CellBaseTestSupport
@_spi(Testing) @_spi(CellRuntimeRecovery) @testable import CellBase

// Stop and resume of one group through `GroupOperatorControl` (design §4
// "Operator control", G9). The stop is a record in the node ledger, signed by
// the node owner, and only the node owner lifts it.
//   stop, restart, resume                    testTheOperatorStopsAGroupAcrossARestartAndResumesIt
//   nobody else is the operator              testNobodyButTheNodeOwnerStopsResumesOrReadsAGroup
//   an older vault file                      testAVaultFileFromBeforeTheStopDoesNotLiftIt
//   the configuration's stop                 testAResumeLeavesAStopTheConfigurationHolds
//   what is not asked of a cell              testAStopIsNotAskedOfACellThatCannotTakeIt
//   one failed ledger write (G18)            testOneFailedLedgerWriteLeavesTheLedgerOpenForEveryOtherStop
final class GroupOperatorControlTests: GroupHostStartTestCase {

    private static let reason = "Stopped by the operator after a notice from the owners."

    private func ledgerRecords(_ anchor: GroupAnchor) throws -> [GroupLedgerRecord] {
        try currentLedger().records.filter { $0.anchor == anchor }
    }

    func testTheOperatorStopsAGroupAcrossARestartAndResumesIt() async throws {
        let stage = try await startStage()
        let anchor = stage.definition.anchor
        let ada = try await identity("student:ada")
        let control = GroupOperatorControl(host: host)

        let stopped = try await control.stop(anchor, reason: "  \(Self.reason)\n", as: stage.nodeOwner)
        XCTAssertTrue(stopped.stopped)
        XCTAssertTrue(stopped.recorded, "the stop is in the node ledger")
        XCTAssertNotNil(stopped.receiptID)
        let record = try XCTUnwrap(try ledgerRecords(anchor).last)
        XCTAssertEqual(record.kind, .stopped)
        XCTAssertEqual(record.reason, Self.reason, "the reason is kept trimmed")
        XCTAssertEqual(record.actor, try descriptor(stage.nodeOwner), "the node owner signs the stop")
        XCTAssertEqual(try ledgerView().group(anchor)?.stop?.reason, Self.reason)
        let status = await host.status(of: anchor)
        XCTAssertEqual(status, .stopped)
        do {
            _ = try await issueRoleThroughTheGroup(stage, to: ada)
            XCTFail("a role was issued by a stopped group")
        } catch {}
        // Stopping again changes nothing in the ledger.
        let count = try ledgerRecords(anchor).count
        let again = try await control.stop(anchor, reason: Self.reason, as: stage.nodeOwner)
        XCTAssertTrue(again.stopped)
        XCTAssertEqual(try ledgerRecords(anchor).count, count, "a second stop was recorded")

        // A new process reads the stop from the ledger.
        let (restarted, report) = try await restartStage(stage)
        XCTAssertEqual(report.status(of: anchor), .stopped)
        let next = GroupOperatorControl(host: host)
        let read = try await next.state(of: anchor, as: restarted.nodeOwner)
        XCTAssertTrue(read.stopped)
        XCTAssertTrue(read.recorded)

        // The resume lifts it, and the group serves again.
        let resumed = try await next.resume(anchor, as: restarted.nodeOwner)
        XCTAssertFalse(resumed.stopped)
        XCTAssertFalse(resumed.recorded)
        XCTAssertEqual(try ledgerRecords(anchor).map(\.kind), [.cells, .active, .stopped, .resumed])
        XCTAssertEqual(try ledgerRecords(anchor).last?.actor, try descriptor(restarted.nodeOwner))
        XCTAssertNil(try ledgerView().group(anchor)?.stop)
        let served = await host.status(of: anchor)
        XCTAssertEqual(served, .ready)
        _ = try await issueRoleThroughTheGroup(restarted, to: ada)
        // So does the next process.
        let (_, after) = try await restartStage(stage)
        XCTAssertEqual(after.status(of: anchor), .ready)
    }

    func testNobodyButTheNodeOwnerStopsResumesOrReadsAGroup() async throws {
        let stage = try await startStage()
        let second = try await secondGroup()
        try await startNode([stage.definition, second.definition])
        let restarted = try await stageOnCurrentNode(
            parties: stage.parties, definition: stage.definition, verifier: stage.verifier)
        let anchor = stage.definition.anchor
        let control = GroupOperatorControl(host: host)
        let stranger = try await identity("not-the-operator")
        let others: [(String, Identity)] = [
            ("a founder", restarted.founder),
            ("the group's cell owner", restarted.cellOwner),
            ("the group's custodian", restarted.parties.custodian),
            ("the other group's cell owner", second.parties.cellOwner),
            ("the other group's founder", try XCTUnwrap(second.parties.founders.first)),
            ("someone unknown", stranger),
        ]
        let before = try currentLedger()
        for (what, identity) in others {
            await assertControlError(.agreementRejected, "stop by \(what)") {
                try await control.stop(anchor, reason: Self.reason, as: identity)
            }
            await assertControlError(.agreementRejected, "state read by \(what)") {
                try await control.state(of: anchor, as: identity)
            }
        }
        XCTAssertEqual(try currentLedger(), before, "a refused operator wrote to the ledger")
        let ready = await host.status(of: anchor)
        XCTAssertEqual(ready, .ready)

        // The operator stops it. Nobody else lifts the stop.
        try await control.stop(anchor, reason: Self.reason, as: restarted.nodeOwner)
        let stopped = try currentLedger()
        for (what, identity) in others {
            await assertControlError(.agreementRejected, "resume by \(what)") {
                try await control.resume(anchor, as: identity)
            }
        }
        XCTAssertEqual(try currentLedger(), stopped, "a refused resume wrote to the ledger")
        let still = await host.status(of: anchor)
        XCTAssertEqual(still, .stopped)
        // The other group is not stopped by this group's stop.
        let other = await host.status(of: second.definition.anchor)
        XCTAssertEqual(other, .awaitingGenesis)
    }

    func testAVaultFileFromBeforeTheStopDoesNotLiftIt() async throws {
        let stage = try await startStage()
        let anchor = stage.definition.anchor
        let olderVaultBytes = try XCTUnwrap(storage.storedBytes(uuid: stage.vault.uuid))
        try await GroupOperatorControl(host: host).stop(anchor, reason: Self.reason, as: stage.nodeOwner)

        // Someone with the disk puts back the vault file from before the stop.
        storage.replaceStoredBytes(uuid: stage.vault.uuid, with: olderVaultBytes)
        let (restarted, report) = try await restartStage(stage)
        XCTAssertEqual(report.status(of: anchor), .stopped, "the ledger's stop holds")
        let ada = try await identity("student:ada")
        do {
            _ = try await issueRoleThroughTheGroup(restarted, to: ada)
            XCTFail("a role was issued under a stop the ledger holds")
        } catch {}
        let lifted = try await GroupOperatorControl(host: host).resume(anchor, as: restarted.nodeOwner)
        XCTAssertFalse(lifted.stopped)
        _ = try await issueRoleThroughTheGroup(restarted, to: ada)
    }

    func testAResumeLeavesAStopTheConfigurationHolds() async throws {
        let stage = try await startStage()
        let anchor = stage.definition.anchor
        try await GroupOperatorControl(host: host).stop(anchor, reason: Self.reason, as: stage.nodeOwner)
        let configured = "Stopped in the node configuration."
        let (restarted, report) = try await restartStage(
            stage, options: GroupStartOptions(configStops: [anchor: configured]))
        XCTAssertEqual(report.status(of: anchor), .stopped)
        XCTAssertEqual(report.group(anchor)?.configuredStop, true)

        let control = GroupOperatorControl(host: host)
        let answer = try await control.resume(anchor, as: restarted.nodeOwner)
        XCTAssertTrue(answer.stopped, "the configuration still stops the group")
        XCTAssertFalse(answer.recorded, "the ledger's stop is lifted")
        XCTAssertNil(try ledgerView().group(anchor)?.stop)
        let status = await host.status(of: anchor)
        XCTAssertEqual(status, .stopped)
        // There is nothing more in the ledger to lift.
        await assertControlError(.refused(OrganizationVaultCellError.stopNotRecorded.reasonCode), "a second resume") {
            try await control.resume(anchor, as: restarted.nodeOwner)
        }

        // Without the configuration's stop the next start serves.
        let (_, cleared) = try await restartStage(stage)
        XCTAssertEqual(cleared.status(of: anchor), .ready)
    }

    func testAStopIsNotAskedOfACellThatCannotTakeIt() async throws {
        let stage = try await startStage()
        let anchor = stage.definition.anchor
        let control = GroupOperatorControl(host: host)
        let before = try currentLedger()
        for reason in ["stop", "", "   ", String(repeating: "a", count: 513), "Stopped\u{0007} by the operator."] {
            await assertControlError(.reasonInvalid, "the reason \(reason.debugDescription)") {
                try await control.stop(anchor, reason: reason, as: stage.nodeOwner)
            }
        }
        XCTAssertEqual(try currentLedger(), before)
        await assertControlError(.notRegistered, "a group the host does not run") {
            try await control.stop(try GroupAnchor(slug: "not-on-this-node"), reason: Self.reason, as: stage.nodeOwner)
        }

        // A group whose vault file is gone has no vault in this process.
        XCTAssertTrue(storage.remove(uuid: stage.vault.uuid))
        let report = try await startNode([stage.definition])
        XCTAssertEqual(report.status(of: anchor), .refused(.storageMissing))
        await assertControlError(.vaultUnavailable, "a group without its vault") {
            try await GroupOperatorControl(host: self.host).stop(anchor, reason: Self.reason, as: stage.nodeOwner)
        }
    }

    private func assertControlError(
        _ expected: GroupOperatorControlError,
        _ what: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () async throws -> GroupOperatorState
    ) async {
        do {
            let answer = try await body()
            XCTFail("\(what): answered \(answer)", file: file, line: line)
        } catch let error as GroupOperatorControlError {
            XCTAssertEqual(error, expected, what, file: file, line: line)
        } catch {
            XCTFail("\(what): \(error)", file: file, line: line)
        }
    }

    func testOneFailedLedgerWriteLeavesTheLedgerOpenForEveryOtherStop() async throws {
        let stage = try await startStage()
        let second = try await secondGroup()
        try await startNode([stage.definition, second.definition])
        let anchor = stage.definition.anchor
        let control = GroupOperatorControl(host: host)
        let ledger = try currentLedger()

        // Storage fails while the operator stops the second group: neither
        // the node ledger nor the cell takes the stop, and the operator is
        // told so.
        storage.failWrites = true
        do {
            _ = try await control.stop(second.definition.anchor, reason: Self.reason, as: stage.nodeOwner)
            XCTFail("a stop storage did not take was reported")
        } catch let error as GroupOperatorControlError {
            guard case .refused = error else { return XCTFail("\(error)") }
        }
        storage.failWrites = false
        XCTAssertEqual(try currentLedger(), ledger, "the failed stop is in the ledger")
        XCTAssertNil(try ledgerView().group(second.definition.anchor)?.stop)

        // The next stop, of another group, is a node-signed ledger record,
        // not a field in its vault's file only.
        let stopped = try await control.stop(anchor, reason: Self.reason, as: stage.nodeOwner)
        XCTAssertTrue(stopped.stopped)
        XCTAssertTrue(stopped.recorded, "one failed write closed the ledger for every group")
        XCTAssertEqual(try ledgerRecords(anchor).last?.kind, .stopped)
        XCTAssertEqual(try ledgerView().group(anchor)?.stop?.reason, Self.reason)
        // And the operator can still lift it in this process.
        let resumed = try await control.resume(anchor, as: stage.nodeOwner)
        XCTAssertFalse(resumed.stopped)
        XCTAssertEqual(try ledgerRecords(anchor).last?.kind, .resumed)

        // A new process reads the same ledger.
        let (_, report) = try await restartStage(stage, definitions: [stage.definition, second.definition])
        XCTAssertNil(report.ledgerRefusal)
        XCTAssertEqual(report.status(of: anchor), .ready)
        XCTAssertEqual(report.status(of: second.definition.anchor), .awaitingGenesis)
    }
}
