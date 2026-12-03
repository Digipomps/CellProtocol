// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
import CellBaseTestSupport
@_spi(Testing) @_spi(CellRuntimeRecovery) @testable import CellBase

// The large-stack question (design §10, Linux CI gate). A restore decodes
// the group cell and the vault cell on whatever thread the caller runs on,
// not through `CellLargeStackCoding`. This suite decodes both, with every
// kind of state they hold filled in, on a thread with the platform's
// default stack and on one with 512 KiB, the stack Darwin gives secondary
// threads and Swift concurrency workers. Passing here is what lets the
// restore path go without `CellLargeStackCoding`; the verified write keeps
// it.
//   both cells on a default and a 512 KiB stack  testBothCellsDecodeOnASecondaryThreadStack
final class GroupCellStackTests: GroupEntityCellTestCase {
    private typealias Ledger = OrganizationVaultCell.LedgerField

    /// Darwin's stack for a secondary thread.
    private static let secondaryThreadStack = 512 * 1024

    private final class Outcome: @unchecked Sendable {
        var vaultSnapshot: Data?
        var groupLog: Data?
        var vaultJournal: Int?
        var logRecords: Int?
        var digests: (vault: Data, group: Data)?
        var failure: String?
    }

    /// Decodes both stored cells on a new thread with `stackSize` (nil: the
    /// platform default) and waits for it.
    private func decodeOnThread(
        stackSize: Int?, vaultUUID: String, groupUUID: String, storage: InMemoryCellStorage
    ) throws -> Outcome {
        let utility = TypedCellUtility(storage: storage)
        try utility.registerIfNeeded(name: String(describing: OrganizationVaultCell.self), type: OrganizationVaultCell.self)
        try utility.registerIfNeeded(name: String(describing: GroupEntityCell.self), type: GroupEntityCell.self)
        let outcome = Outcome()
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            defer { done.signal() }
            guard case .loaded(let vaultCell) = utility.loadTypedEmitCellResult(with: vaultUUID),
                  let vault = vaultCell as? OrganizationVaultCell,
                  case .loaded(let groupCell) = utility.loadTypedEmitCellResult(with: groupUUID),
                  let group = groupCell as? GroupEntityCell else {
                outcome.failure = "a stored cell did not decode"
                return
            }
            outcome.vaultSnapshot = vault.persistedSnapshotData
            outcome.groupLog = group.persistedLogData
            // What a start decodes from the cells next: the vault's snapshot
            // and the group's log.
            outcome.vaultJournal = vault.persistedSnapshotData
                .flatMap { try? JSONDecoder().decode(OrganizationVaultSnapshot.self, from: $0) }?.journal.count
            outcome.logRecords = group.persistedLogData
                .flatMap { try? JSONDecoder().decode(GroupProposalLog.self, from: $0) }?.records.count
            if let vaultDigest = try? vault.persistedStateDigest(), let groupDigest = try? group.persistedStateDigest() {
                outcome.digests = (vaultDigest, groupDigest)
            }
        }
        if let stackSize {
            thread.stackSize = stackSize
        }
        thread.start()
        done.wait()
        return outcome
    }

    func testBothCellsDecodeOnASecondaryThreadStack() async throws {
        let stage = try await makeGroupStage(founderNames: ["kjetil", "sara"])
        let (group, kjetil, sara) = (stage.group, stage.founders[0], stage.founders[1])

        // Every kind of state the two cells hold: issued roles, a revocation
        // and its status list, an amended policy, an owner-decided
        // catalogue, a rejected proposal and proposals that wait.
        var issued: [String] = []
        for name in ["ada", "grace", "linus"] {
            let student = try await identity("student:\(name)")
            issued.append(try await issueRoleThroughTheGroup(stage, to: student))
        }
        let revocation = try await createProposal(revokeRequest([issued[0]]), in: group, as: kjetil)
        let revoked = try await decide(revocation, in: group, as: kjetil)
        XCTAssertEqual(revoked[Proposal.status], .string("signed"))
        let amendment = try await createProposal(amendRequest(templateID: OwnershipAgreement.allTwo.templateID), in: group, as: kjetil)
        try await decide(amendment, in: group, as: kjetil)
        let amended = try await decide(amendment, in: group, as: sara)
        XCTAssertEqual(amended[Proposal.status], .string("signed"))
        let catalogue = try created(from: try await group.set(
            keypath: GroupEntityContract.cataloguePropose,
            value: .object([
                Proposal.mode: .string("closed"),
                Proposal.roles: .list([
                    .object(["id": .string(TestRole.student), "labels": .object(["nb-NO": .string("Student"), "en-US": .string("Student")])]),
                    .object(["id": .string(TestRole.alumnus), "labels": .object(["nb-NO": .string("Alumnus"), "en-US": .string("Alumnus")])]),
                ]),
            ]),
            requester: kjetil), "catalogue.propose")
        try await decide(catalogue, in: group, as: kjetil)
        let applied = try await decide(catalogue, in: group, as: sara)
        XCTAssertEqual(applied[Proposal.status], .string("signed"))
        let refused = try await createProposal(amendRequest(templateID: OwnershipAgreement.oneAlone.templateID), in: group, as: kjetil)
        try await decide(refused, in: group, as: sara, .reject)
        let waiting = try await identity("student:waiting")
        for _ in 0..<8 {
            _ = try await createProposal(try roleRequest(subject: waiting), in: group, as: sara)
        }
        let records = group.currentLog.records.count
        XCTAssertEqual(records, 15)
        let log = try XCTUnwrap(group.persistedLogData)
        let ledger = try await vaultLedger(stage.vault, as: stage.cellOwner)
        XCTAssertEqual(rows(ledger[Ledger.credentials]).count, 3)
        guard case .integer(let journal)? = try await vaultJournalCount(stage) else {
            return XCTFail("the vault shows no journal count")
        }
        XCTAssertGreaterThanOrEqual(journal, 6)
        let snapshot = try XCTUnwrap(stage.vault.persistedSnapshotData)

        for stackSize in [nil, Self.secondaryThreadStack] {
            let outcome = try decodeOnThread(
                stackSize: stackSize, vaultUUID: stage.vault.uuid, groupUUID: group.uuid, storage: storage)
            let what = stackSize.map { "a \($0 / 1024) KiB stack" } ?? "the default stack"
            XCTAssertNil(outcome.failure, what)
            XCTAssertEqual(outcome.vaultSnapshot, snapshot, what)
            XCTAssertEqual(outcome.groupLog, log, what)
            XCTAssertEqual(outcome.logRecords, records, what)
            XCTAssertEqual(outcome.vaultJournal, journal, what)
            XCTAssertEqual(outcome.digests?.vault, try stage.vault.persistedStateDigest(), what)
            XCTAssertEqual(outcome.digests?.group, try group.persistedStateDigest(), what)
        }
    }
}
