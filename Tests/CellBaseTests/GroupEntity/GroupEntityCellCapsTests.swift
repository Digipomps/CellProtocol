// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
import CellBaseTestSupport
@_spi(Testing) @_spi(CellRuntimeRecovery) @testable import CellBase

// Per-group caps of the group cell (design G7: another group, or one owner,
// cannot starve the group). Both caps refuse what would go over them and
// drop nothing that is already held.
//   proposals that wait                      testTheSixtyFifthPendingProposalIsRefusedUntilOneIsDecided
//   drafts                                   testADraftOverTheCapIsRefusedAndNoOtherDraftIsDropped
//   drafts of former owners                  testADraftOfSomeoneWhoIsNoOwnerIsDroppedAtTheNextAccess
//   owners, so each has a draft place        testAnAmendmentPastTheOwnerCapIsRefusedSoEveryOwnerHasADraftPlace
final class GroupEntityCellCapsTests: GroupEntityCellTestCase {
    private var maximumPending: Int { GroupEntityCell.maximumPendingProposals }
    private var maximumDrafts: Int { GroupEntityCell.maximumDrafts }

    private func pendingCount(_ group: GroupEntityCell) -> Int {
        group.currentLog.records.filter { $0.status == .pending }.count
    }

    func testTheSixtyFifthPendingProposalIsRefusedUntilOneIsDecided() async throws {
        let stage = try await makeGroupStage()
        let (group, founder) = (stage.group, stage.founder)
        let ada = try await identity("student:ada")
        var created: [CreatedProposal] = []
        for _ in 0..<maximumPending {
            created.append(try await createProposal(try roleRequest(subject: ada), in: group, as: founder))
        }
        XCTAssertEqual(pendingCount(group), maximumPending)
        let journal = try await vaultJournalCount(stage)
        let logBefore = group.currentLog
        let stored = try await storedLog(of: group)

        // One more of any kind is refused, and nothing is asked of the vault.
        await assertGroupError(.refused("too_many_pending"), "a proposal over the cap") {
            try await self.createProposal(try self.roleRequest(subject: ada), in: group, as: founder)
        }
        await assertGroupError(.refused("too_many_pending"), "a catalogue proposal over the cap") {
            try await group.set(
                keypath: GroupEntityContract.cataloguePropose,
                value: .object([
                    Proposal.mode: .string("closed"),
                    Proposal.roles: .list([.object(["id": .string(TestRole.alumnus), "labels": .object(["nb-NO": .string("Alumnus"), "en-US": .string("Alumnus")])])]),
                ]),
                requester: founder)
        }
        await assertGroupError(.refused("too_many_pending"), "a revocation over the cap") {
            try await self.createProposal(self.revokeRequest(["urn:uuid:\(UUID().uuidString)"]), in: group, as: founder)
        }
        XCTAssertEqual(group.currentLog, logBefore, "a refused proposal changed the log")
        let storedAfter = try await storedLog(of: group)
        XCTAssertEqual(storedAfter, stored, "a refused proposal was stored")
        let journalAfter = try await vaultJournalCount(stage)
        XCTAssertEqual(journalAfter, journal)

        // Deciding one makes room for exactly one more.
        let decided = try await decide(try XCTUnwrap(created.first), in: group, as: founder)
        XCTAssertEqual(decided[Proposal.status], .string("signed"))
        XCTAssertEqual(pendingCount(group), maximumPending - 1)
        _ = try await createProposal(try roleRequest(subject: ada), in: group, as: founder)
        XCTAssertEqual(pendingCount(group), maximumPending)
        await assertGroupError(.refused("too_many_pending"), "a proposal over the cap again") {
            try await self.createProposal(try self.roleRequest(subject: ada), in: group, as: founder)
        }
    }

    func testADraftOverTheCapIsRefusedAndNoOtherDraftIsDropped() async throws {
        let stage = try await makeGroupStage()
        let group = stage.group
        // The cell holds drafts by requester. Founders and owners are fewer
        // than the cap, so the cap is reached here through the cell's own
        // draft store, as many requesters would reach it.
        var holders: [Identity] = []
        for index in 0..<maximumDrafts {
            let holder = try await identity("drafter:\(index)")
            try group.updateDraft(of: holder) { $0.newRole.recipient = "R-\(index)" }
            holders.append(holder)
        }
        XCTAssertEqual(group.draftCount, maximumDrafts)

        // One more requester is refused, and every held draft stays as it was.
        let late = try await identity("drafter:late")
        XCTAssertThrowsError(try group.updateDraft(of: late) { $0.newRole.recipient = "R-late" }) { error in
            XCTAssertEqual(error as? GroupEntityCellError, .refused("too_many_drafts"))
        }
        XCTAssertEqual(group.draftCount, maximumDrafts)
        XCTAssertEqual(group.draft(of: late), GroupEntityCell.Draft())
        for (index, holder) in holders.enumerated() {
            XCTAssertEqual(group.draft(of: holder).newRole.recipient, "R-\(index)", "draft \(index) was dropped")
        }

        // A requester who holds a draft still changes it, and clearing one
        // makes room for the requester who was refused.
        let first = try XCTUnwrap(holders.first)
        try group.updateDraft(of: first) { $0.newRole.role = TestRole.student }
        XCTAssertEqual(group.draft(of: first).newRole.role, TestRole.student)
        try group.updateDraft(of: first) { $0 = GroupEntityCell.Draft() }
        XCTAssertEqual(group.draftCount, maximumDrafts - 1)
        try group.updateDraft(of: late) { $0.newRole.recipient = "R-late" }
        XCTAssertEqual(group.draft(of: late).newRole.recipient, "R-late")
        XCTAssertEqual(group.draftCount, maximumDrafts)
    }

    func testADraftOfSomeoneWhoIsNoOwnerIsDroppedAtTheNextAccess() async throws {
        let stage = try await makeGroupStage()
        let (group, founder) = (stage.group, stage.founder)
        for index in 0..<maximumDrafts {
            let holder = try await identity("drafter:\(index)")
            try group.updateDraft(of: holder) { $0.newRole.recipient = "R-\(index)" }
        }
        XCTAssertEqual(group.draftCount, maximumDrafts)

        // The founder is an owner and has no draft. Drafts held for anyone
        // who is no owner are dropped at the next access inside the gate,
        // so they cannot keep an owner out.
        let admitted = await admit(founder, to: group)
        XCTAssertEqual(admitted, .signed)
        _ = try await group.set(
            keypath: GroupEntityContract.newRoleRoleSet, value: .string(TestRole.student), requester: founder)
        XCTAssertEqual(group.draftCount, 1)
        XCTAssertEqual(group.draft(of: founder).newRole.role, TestRole.student)
    }

    func testAnAmendmentPastTheOwnerCapIsRefusedSoEveryOwnerHasADraftPlace() async throws {
        XCTAssertLessThanOrEqual(GroupEntityCell.maximumOwners, maximumDrafts, "owners can outnumber draft places")
        let names = (0..<GroupEntityCell.maximumOwners).map { "owner-\($0)" }
        let stage = try await makeGroupStage(founderNames: names)
        let (group, founder) = (stage.group, stage.founder)
        let logBefore = group.currentLog

        // One owner more than the cap is refused, and nothing is proposed.
        let late = try await identity("founder:late")
        await assertGroupError(.refused("too_many_owners"), "an owner past the cap") {
            try await self.createProposal(self.amendRequest(addOwner: try self.descriptor(late)), in: group, as: founder)
        }
        XCTAssertEqual(group.currentLog, logBefore, "a refused amendment changed the log")

        // At the cap every owner still has a place for a draft.
        for owner in stage.parties.founders {
            let admitted = await admit(owner, to: group)
            XCTAssertEqual(admitted, .signed)
            _ = try await group.set(
                keypath: GroupEntityContract.newRoleRoleSet, value: .string(TestRole.student), requester: owner)
        }
        XCTAssertEqual(group.draftCount, GroupEntityCell.maximumOwners)
    }
}
