// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
import CellBaseTestSupport
@_spi(Testing) @_spi(CellRuntimeRecovery) @testable import CellBase

// The node ledger under external anchoring, at the host (design §6, G16).
// Whoever holds the disk can put back the whole node as it once was: the
// directory cell, the node anchor and every cell file. With an external
// anchor that newer heads were published to, that is refused. On the
// same-node tier it is not, and the test says so as the stated limit.
//   a cut-back behind the external head      testALedgerCutBackBehindTheExternalHeadIsRefused
//   the same cut-back on one node (limit)    testKnownLimitOnTheSameNodeTierACutBackLedgerPassesAndItsStopIsGone
//   publish fails during an append           testAHeadWhosePublishFailedIsPublishedAtTheNextStartBeforeAnythingServes
//   a stop whose publish failed               testAStopWhosePublishFailedIsNotRecordedUntilTheExternalAnchorHoldsIt
final class GroupHostLedgerAnchoringTests: GroupHostStartTestCase {

    /// An external anchor the test can make refuse a publish.
    private final class TestHeadAnchor: GroupLedgerHeadAnchoring, @unchecked Sendable {
        private let lock = NSLock()
        private var head: GroupLedgerHead?
        private var refusing = false
        private var refused = 0

        var refusesPublish: Bool {
            get { locked { refusing } }
            set { locked { refusing = newValue } }
        }

        var refusedPublishes: Int { locked { refused } }

        func publish(_ head: GroupLedgerHead) async throws {
            try locked {
                if refusing {
                    refused += 1
                    throw GroupEntityTestFailure(what: "the external anchor refused the publish")
                }
                self.head = head
            }
        }

        func latest() async throws -> GroupLedgerHead? {
            locked { head }
        }

        private func locked<T>(_ body: () throws -> T) rethrows -> T {
            lock.lock()
            defer { lock.unlock() }
            return try body()
        }
    }

    /// Everything the storage owner holds of a node: cell storage and the
    /// node anchor directory.
    private struct HeldNode {
        var cells: [String: Data]
        var anchorFiles: [String: Data]
    }

    private static let reason = "Stopped by the operator after a notice from the owners."

    private func holdNode() throws -> HeldNode {
        var files: [String: Data] = [:]
        for file in try FileManager.default.contentsOfDirectory(at: anchorDirectory, includingPropertiesForKeys: nil) {
            files[file.lastPathComponent] = try Data(contentsOf: file)
        }
        return HeldNode(cells: storage.snapshot(), anchorFiles: files)
    }

    /// Puts the node back as `held`, as the holder of the disk can.
    private func putBack(_ held: HeldNode) throws {
        storage.removeAll()
        for (uuid, bytes) in held.cells {
            storage.replaceStoredBytes(uuid: uuid, with: bytes)
        }
        for file in try FileManager.default.contentsOfDirectory(at: anchorDirectory, includingPropertiesForKeys: nil) {
            try FileManager.default.removeItem(at: file)
        }
        for (name, bytes) in held.anchorFiles {
            try bytes.write(to: anchorDirectory.appendingPathComponent(name))
        }
        XCTAssertEqual(storage.snapshot(), held.cells)
    }

    /// The founded fixture group, a copy of the node as it is now, and the
    /// operator's stop recorded after that copy.
    private func stopAfterACopy() async throws -> (stage: GroupStage, copy: HeldNode, headAtCopy: GroupLedgerHead) {
        let stage = try await startStage()
        let copy = try holdNode()
        let headAtCopy = try currentLedger().head
        let stopped = try await GroupOperatorControl(host: host).stop(
            stage.definition.anchor, reason: Self.reason, as: stage.nodeOwner)
        XCTAssertTrue(stopped.stopped)
        XCTAssertTrue(stopped.recorded)
        XCTAssertGreaterThan(try currentLedger().head.sequence, headAtCopy.sequence)
        return (stage, copy, headAtCopy)
    }

    func testALedgerCutBackBehindTheExternalHeadIsRefused() async throws {
        let external = TestHeadAnchor()
        ledgerAnchoring = .external(external)
        let (stage, copy, headAtCopy) = try await stopAfterACopy()
        let anchor = stage.definition.anchor
        let newest = try currentLedger().head
        let published = try await external.latest()
        XCTAssertEqual(published, newest, "the stop's head was not published")
        let directory = try XCTUnwrap(directoryCellUUID)

        // The holder of the disk puts back the node from before the stop:
        // an older head the node owner signed, its node anchor, and the
        // vault file without the stop.
        try putBack(copy)
        let stored = try await storedLedger(directoryUUID: directory)
        let ledger = try XCTUnwrap(stored)
        XCTAssertEqual(ledger.head, headAtCopy)
        let nodeKey = try descriptor(nodeOwner)
        XCTAssertEqual(ledger.verdict(nodeKey: nodeKey), .valid, "on its own the older ledger verifies")
        XCTAssertEqual(ledger.verdict(nodeKey: nodeKey, knownHeads: [newest]), .sequenceRegression)

        for what in ["the start on the cut-back node", "the start after that"] {
            let before = storage.snapshot()
            let report = try await startNode([stage.definition])
            XCTAssertEqual(report.ledgerRefusal, .ledgerInvalid, what)
            XCTAssertEqual(report.status(of: anchor), .refused(.ledgerInvalid), what)
            XCTAssertEqual(report.group(anchor)?.trustTier, .pinned, what)
            let vault = await liveVault(stage.definition)
            XCTAssertNil(vault, "\(what): a vault serves on a cut-back ledger")
            XCTAssertEqual(storage.snapshot(), before, "\(what): storage was written")
            let latest = try await external.latest()
            XCTAssertEqual(latest, newest, "\(what): the external head was moved back")
        }
    }

    func testKnownLimitOnTheSameNodeTierACutBackLedgerPassesAndItsStopIsGone() async throws {
        // Stated limit (design §2): without external anchoring, cutting the
        // ledger back to an older signed head passes local verification,
        // and a runtime stop recorded after that head is gone. Only a stop
        // carried in configuration survives the storage owner here. This
        // test holds the limit as it is; it is not a guarantee.
        ledgerAnchoring = .sameNode(acknowledging: .pinOnSameDisk)
        let (stage, copy, headAtCopy) = try await stopAfterACopy()
        let anchor = stage.definition.anchor
        try putBack(copy)

        let (restarted, report) = try await restartStage(stage)
        XCTAssertNil(report.ledgerRefusal, "the same-node tier saw the cut")
        XCTAssertEqual(report.status(of: anchor), .ready, "the stop recorded after the head survived the cut")
        XCTAssertEqual(try currentLedger().head, headAtCopy)
        XCTAssertNil(try ledgerView().group(anchor)?.stop)
        let ada = try await identity("student:ada")
        _ = try await issueRoleThroughTheGroup(restarted, to: ada)

        // A stop the configuration carries is not in the ledger, and holds.
        let (_, configured) = try await restartStage(
            stage, options: GroupStartOptions(configStops: [anchor: Self.reason]))
        XCTAssertEqual(configured.status(of: anchor), .stopped)
    }

    func testAHeadWhosePublishFailedIsPublishedAtTheNextStartBeforeAnythingServes() async throws {
        let external = TestHeadAnchor()
        ledgerAnchoring = .external(external)
        let stage = try await startStage()
        let anchor = stage.definition.anchor
        let copy = try holdNode()
        let headAtCopy = try currentLedger().head
        let publishedAtCopy = try await external.latest()
        XCTAssertEqual(publishedAtCopy, headAtCopy)

        // The stop's append reaches the directory cell and the node anchor,
        // and the external anchor refuses its head. The stop holds here, in
        // the vault cell's own record, and is not reported as recorded: a
        // head only this node knows can be cut back unseen.
        external.refusesPublish = true
        let stopped = try await GroupOperatorControl(host: host).stop(anchor, reason: Self.reason, as: stage.nodeOwner)
        XCTAssertTrue(stopped.stopped)
        XCTAssertFalse(stopped.recorded, "a stop whose head the external anchor refused was reported as recorded")
        XCTAssertGreaterThanOrEqual(external.refusedPublishes, 1)
        let status = await host.status(of: anchor)
        XCTAssertEqual(status, .stopped)
        let newest = try currentLedger().head
        XCTAssertGreaterThan(newest.sequence, headAtCopy.sequence)
        let behind = try await external.latest()
        XCTAssertEqual(behind, headAtCopy, "the refused head is known outside the node")

        // A start while the anchor still refuses: the ledger is not relied
        // on, and nothing is written.
        var before = storage.snapshot()
        var report = try await startNode([stage.definition])
        XCTAssertEqual(report.ledgerRefusal, .ledgerUnavailable)
        XCTAssertEqual(report.status(of: anchor), .refused(.ledgerUnavailable))
        XCTAssertEqual(storage.snapshot(), before)

        // The next start publishes the node's head before any group serves,
        // and the stop holds.
        external.refusesPublish = false
        report = try await startNode([stage.definition])
        XCTAssertNil(report.ledgerRefusal)
        XCTAssertEqual(report.status(of: anchor), .stopped)
        XCTAssertEqual(try currentLedger().head, newest)
        let caughtUp = try await external.latest()
        XCTAssertEqual(caughtUp, newest, "the start did not publish the head the anchor missed")

        // So the cut-back that the refused publish left open is refused now.
        try putBack(copy)
        before = storage.snapshot()
        report = try await startNode([stage.definition])
        XCTAssertEqual(report.ledgerRefusal, .ledgerInvalid)
        XCTAssertEqual(report.status(of: anchor), .refused(.ledgerInvalid))
        XCTAssertEqual(storage.snapshot(), before)
    }

    func testAStopWhosePublishFailedIsNotRecordedUntilTheExternalAnchorHoldsIt() async throws {
        let external = TestHeadAnchor()
        ledgerAnchoring = .external(external)
        let stage = try await startStage()
        let anchor = stage.definition.anchor
        let headBefore = try currentLedger().head
        let control = GroupOperatorControl(host: host)

        // The anchor refuses: the stop holds on this node and is not
        // recorded, also when the operator asks again.
        external.refusesPublish = true
        for attempt in ["the stop", "the stop asked again"] {
            let stopped = try await control.stop(anchor, reason: Self.reason, as: stage.nodeOwner)
            XCTAssertTrue(stopped.stopped, attempt)
            XCTAssertFalse(stopped.recorded, "\(attempt): recorded while the external anchor refused its head")
            let status = await host.status(of: anchor)
            XCTAssertEqual(status, .stopped, attempt)
            XCTAssertNil(host.entry(for: anchor)?.state.stop, "\(attempt): the table took a stop the anchor does not hold")
            let published = try await external.latest()
            XCTAssertEqual(published, headBefore, attempt)
        }
        XCTAssertGreaterThanOrEqual(external.refusedPublishes, 2, "the publish was not tried again")

        // The anchor takes heads again: the stop asked once more is
        // published and recorded, and the head the node relies on is the one
        // outside it.
        external.refusesPublish = false
        let stopped = try await control.stop(anchor, reason: Self.reason, as: stage.nodeOwner)
        XCTAssertTrue(stopped.stopped)
        XCTAssertTrue(stopped.recorded)
        XCTAssertNotNil(host.entry(for: anchor)?.state.stop)
        let newest = try currentLedger().head
        XCTAssertGreaterThan(newest.sequence, headBefore.sequence)
        let published = try await external.latest()
        XCTAssertEqual(published, newest)
        XCTAssertEqual(try ledgerView().group(anchor)?.stop?.reason, Self.reason)
    }
}
