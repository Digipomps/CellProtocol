// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
@testable import CellBase

// The group cell's own log and its mutation gate (guarantee G5).
//   hash-chained events            testProposalLogChain
//   one mutation at a time         testMutationGateRunsOneAtATimeInArrivalOrder
//   one gate per cell              testEachGateIsItsOwn
final class GroupProposalLogTests: GroupEntityPureTestCase {

    private func proposal(by proposer: Identity, payload: Data) throws -> OrganizationActionProposal {
        OrganizationActionProposal(
            organizationAnchorID: FixtureGroup.anchorID,
            policyHash: Data(repeating: 0x01, count: 32),
            actionClass: OrganizationActionClass.roleIssue,
            payloadHash: Data(repeating: 0x02, count: 32),
            payloadSummary: "Rolle: researcher",
            audience: FixtureGroup.anchorID,
            createdAt: FixtureGroup.sealedAt,
            expiresAt: FixtureGroup.genesisOpenUntil,
            nonce: payload,
            proposer: try descriptor(proposer)
        )
    }

    /// Every transition appends a hash-chained event. A changed, removed or
    /// reordered event breaks the chain, and a broken chain is not extended.
    func testProposalLogChain() async throws {
        let owner = try await identity("founder:kjetil")
        let t0 = FixtureGroup.duringGenesis
        var log = GroupProposalLog()
        XCTAssertTrue(log.isIntact(), "an empty log is intact")

        let first = try proposal(by: owner, payload: Data("one".utf8))
        log.records.append(GroupProposalRecord(proposal: first, payloadJSON: Data("{\"a\":1}".utf8)))
        try log.append(GroupProposalEventKind.created, proposalID: first.proposalID,
                       actorUUID: owner.uuid, detail: "role.issue", now: t0)
        try log.append(GroupProposalEventKind.approved, proposalID: first.proposalID,
                       actorUUID: owner.uuid, detail: "", now: t0.addingTimeInterval(1))
        try log.append(GroupProposalEventKind.signed, proposalID: first.proposalID,
                       actorUUID: owner.uuid, detail: "journal 2", now: t0.addingTimeInterval(2))

        XCTAssertEqual(log.events.map(\.sequence), [1, 2, 3])
        XCTAssertEqual(log.events.map(\.kind), ["created", "approved", "signed"])
        XCTAssertNil(log.events[0].previousEventHash)
        XCTAssertEqual(log.events[1].previousEventHash, try log.events[0].eventHash())
        XCTAssertEqual(log.events[2].previousEventHash, try log.events[1].eventHash())
        XCTAssertEqual(log.events[0].at, "2026-12-02T12:00:00Z")
        XCTAssertEqual(try log.events[0].eventHash().count, 32)
        XCTAssertNotEqual(try log.events[0].eventHash(), try log.events[1].eventHash())
        XCTAssertTrue(log.isIntact())

        // The log is stored as bytes and read back: same chain, same records.
        let stored = try JSONEncoder().encode(log)
        let restored = try JSONDecoder().decode(GroupProposalLog.self, from: stored)
        XCTAssertEqual(restored, log)
        XCTAssertTrue(restored.isIntact())
        XCTAssertEqual(restored.records.first?.payloadJSON, Data("{\"a\":1}".utf8), "payload bytes are kept as they came")
        XCTAssertEqual(restored.records.first?.status, .pending)

        // Each field of an event is under the hash.
        let changes: [(String, (inout GroupProposalEvent) -> Void)] = [
            ("kind", { $0.kind = GroupProposalEventKind.rejected }),
            ("detail", { $0.detail = "changed" }),
            ("actor", { $0.actorUUID = "someone-else" }),
            ("proposal", { $0.proposalID = nil }),
            ("time", { $0.at = "2026-12-03T00:00:00Z" }),
        ]
        for (name, change) in changes {
            var tampered = log
            change(&tampered.events[1])
            XCTAssertFalse(tampered.isIntact(), "a changed \(name) must break the chain")
        }

        var removed = log
        removed.events.remove(at: 1)
        XCTAssertFalse(removed.isIntact(), "an event taken out of the middle")

        var reordered = log
        reordered.events.swapAt(1, 2)
        XCTAssertFalse(reordered.isIntact(), "reordered events")

        var renumbered = log
        renumbered.events[0].sequence = 0
        XCTAssertFalse(renumbered.isIntact(), "the chain counts from 1")

        var headless = log
        headless.events.removeFirst()
        XCTAssertFalse(headless.isIntact(), "the first event cannot be dropped")

        // What the chain cannot show: the latest events cut off. The vault
        // journal is the tripwire for it.
        var truncated = log
        truncated.events.removeLast()
        XCTAssertTrue(truncated.isIntact())

        // A broken chain is not extended, and an unknown kind is not written.
        var broken = log
        broken.events[0].detail = "changed"
        XCTAssertThrowsError(try broken.append(GroupProposalEventKind.expired, proposalID: first.proposalID,
                                               actorUUID: owner.uuid, detail: "", now: t0)) {
            XCTAssertEqual($0 as? GroupProposalLogError, .chainBroken)
        }
        XCTAssertEqual(broken.events.count, 3)
        XCTAssertThrowsError(try log.append("resumed", proposalID: nil, actorUUID: owner.uuid, detail: "", now: t0)) {
            XCTAssertEqual($0 as? GroupProposalLogError, .unknownKind("resumed"))
        }
        XCTAssertEqual(log.events.count, 3)
        XCTAssertEqual(GroupProposalEventKind.all.count, 7)
    }

    /// The event hash is one fixed value another runtime can reach: SHA-256
    /// over the tag and the canonical JSON of the event, computed here by
    /// hand and outside this code base.
    func testEventHashIsTheTaggedCanonicalEncoding() throws {
        let event = GroupProposalEvent(
            sequence: 1, previousEventHash: nil, at: "2026-12-02T12:00:00Z",
            kind: GroupProposalEventKind.created, proposalID: "prop-1",
            actorUUID: "0B5B0B0E-0000-4000-8000-000000000001", detail: "role.issue")
        let canonical = "{\"actorUUID\":\"0B5B0B0E-0000-4000-8000-000000000001\",\"at\":\"2026-12-02T12:00:00Z\","
            + "\"detail\":\"role.issue\",\"kind\":\"created\",\"proposalID\":\"prop-1\",\"sequence\":1}"
        XCTAssertEqual(String(decoding: try CanonicalPayloadEncoder.data(for: event), as: UTF8.self), canonical)
        XCTAssertEqual(
            try event.eventHash().map { String(format: "%02x", $0) }.joined(),
            "d06b3ee799b55e6417592ed49afd04378b7240e47578bcab4ac60b4bf805da71"
        )
    }

    /// The gate lets one mutation run at a time and hands over in arrival
    /// order.
    func testMutationGateRunsOneAtATimeInArrivalOrder() async throws {
        actor Trace {
            var inside = 0
            var overlapped = false
            var order: [Int] = []
            func enter(_ id: Int) {
                inside += 1
                if inside > 1 { overlapped = true }
                order.append(id)
            }
            func leave() { inside -= 1 }
        }
        let gate = GroupMutationGate()
        let trace = Trace()

        await gate.acquire()
        var waiting: [Task<Void, Never>] = []
        for id in 1...5 {
            waiting.append(Task {
                await gate.acquire()
                await trace.enter(id)
                try? await Task.sleep(nanoseconds: 2_000_000)
                await trace.leave()
                await gate.release()
            })
            // This one is in the gate's queue before the next is started.
            try await withTimeout(seconds: 20, "task \(id) never reached the gate") {
                while await gate.waiterCount < id {
                    try await Task.sleep(nanoseconds: 1_000_000)
                }
            }
        }
        let queued = await gate.waiterCount
        XCTAssertEqual(queued, 5)
        let before = await trace.order
        XCTAssertEqual(before, [], "nothing runs while the gate is held")
        await gate.release()
        for task in waiting {
            await task.value
        }

        let order = await trace.order
        XCTAssertEqual(order, [1, 2, 3, 4, 5])
        let overlapped = await trace.overlapped
        XCTAssertFalse(overlapped)
        // Open again afterwards.
        await gate.acquire()
        await gate.release()
    }

    /// One gate per cell: holding one group's gate does not hold another's.
    func testEachGateIsItsOwn() async throws {
        let first = GroupMutationGate()
        let second = GroupMutationGate()
        await first.acquire()
        try await withTimeout(seconds: 20, "the second gate waited behind the first") {
            await second.acquire()
            await second.release()
        }
        let waitingOnFirst = await first.waiterCount
        XCTAssertEqual(waitingOnFirst, 0)
        await first.release()
    }
}
