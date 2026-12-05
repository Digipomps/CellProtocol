// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
@testable import CellBase

// Can the owner reach every action the group's purpose names, on the surfaces
// the group's definition builds? Asked through the renderer's own condition
// evaluation (`SkeletonReachabilityAudit`), not by reading the JSON.
// FORMAALSSPEC: test.skeleton.no-unreachable-elements and
// test.skeleton.purpose-actions-reachable.
//
//   every action §3 names is on a group surface, and every one is a key the
//   group cell answers                     testEveryActionThePurposeNamesIsOnAGroupSurface
//   «Gi rolle» hides none of its ways in   testTheGiveRoleSurfaceHidesNoWayIn
//   the owner surface hides no way in, also where the renderer has no root
//   data (CellApple): approve and reject are in the proposal rows, and the
//   heading «waiting for approval» is read in the first row (Kjetil
//   2026-12-05)                            testTheOwnerSurfaceHidesNoWayInWithoutRootData
//   with root data, nothing on the owner surface is hidden
//                                          testTheOwnerSurfaceHidesNoWayInWhereTheRendererHasRootData
//   each of the three pickers sets its choice through the cell's own set
//   key, without root data                 testEveryPickerSetsItsChoiceThroughAKeyOfTheCell
//   a journal time stays on one line in a column of its own
//                                          testTheJournalTimeHasAFixedColumnAndOneLine
//   no group surface is a way into the membership cell
//                                          testNoGroupSurfaceIsAWayIntoTheMembershipCell
//   «Mine roller» reads only `myRole.state`, offers no action, shows
//   «Brukes av» only for a row that has it, and shows the revocation note
//   without root data                      testMineRollerReadsOnlyTheHoldersStateAndShowsUsedByOnlyWithData
final class GroupSurfaceReachabilityTests: GroupEntityPureTestCase {
    private let prefix = GroupEntityContract.label + "."

    private func definition() throws -> GroupDefinition {
        try GroupDefinition.decode(try Data(contentsOf: FixtureGroup.fixtureURL("group-definition.informasjonssystemer.json")))
    }

    private func skeleton(_ surface: GroupSurface) throws -> SkeletonElement {
        try GroupSurfaceConfiguration.skeleton(surface, for: try definition())
    }

    private func action(_ key: String) -> String { prefix + key }

    /// What the owner surface must offer: approve, reject, propose a new
    /// owner, propose another agreement, revoke a role, open «Gi rolle».
    private var ownerActions: Set<String> {
        Set([
            GroupEntityContract.proposalApprove, GroupEntityContract.proposalReject,
            GroupEntityContract.ownerPropose, GroupEntityContract.agreementPropose,
            GroupEntityContract.roleRevoke, GroupEntityContract.roleNew,
        ].map(action))
    }

    /// What «Gi rolle» must offer: the recipient, the validity, send, cancel.
    private var newRoleActions: Set<String> {
        Set([
            GroupEntityContract.newRoleRecipientSet, GroupEntityContract.newRoleValidUntilSet,
            GroupEntityContract.newRoleSubmit, GroupEntityContract.newRoleCancel,
        ].map(action))
    }

    /// The renderer that has the referenced cells' state at root. Porthole on
    /// the web resolves a root-scoped condition against its `rootData`.
    private let withRootData = SkeletonReachabilityContext(root: true)

    /// The picker keys: each picker names one, and it is a set key of the
    /// cell's (choosing a template, a role, a cohort).
    private var pickerActions: [String: String] {
        [
            "group.state.selectedTemplate": action(GroupEntityContract.agreementTemplateSet),
            "group.state.newRole.selectedRole": action(GroupEntityContract.newRoleRoleSet),
            "group.state.newRole.selectedCohort": action(GroupEntityContract.newRoleCohortSet),
        ]
    }

    func testEveryActionThePurposeNamesIsOnAGroupSurface() throws {
        let owner = SkeletonReachabilityAudit.reachableActionKeypaths(try skeleton(.owner), context: withRootData)
        let newRole = SkeletonReachabilityAudit.reachableActionKeypaths(try skeleton(.newRole), context: withRootData)
        XCTAssertEqual(owner, ownerActions.union([action(GroupEntityContract.agreementTemplateSet)]), "the owner surface")
        XCTAssertEqual(newRole, newRoleActions.union([
            action(GroupEntityContract.newRoleRoleSet), action(GroupEntityContract.newRoleCohortSet),
        ]), "«Gi rolle»")
        for found in owner.union(newRole).sorted() {
            XCTAssertTrue(found.hasPrefix(prefix), "\(found) is not read through the group label")
            XCTAssertTrue(GroupEntityContract.writeKeys.contains(String(found.dropFirst(prefix.count))),
                          "\(found) is not a key the group cell answers")
        }
    }

    func testTheGiveRoleSurfaceHidesNoWayIn() throws {
        let surface = try skeleton(.newRole)
        let findings = SkeletonReachabilityAudit.audit(surface, requiredActionKeypaths: newRoleActions)
        XCTAssertEqual(findings, [], "«Gi rolle»")
        XCTAssertEqual(SkeletonReachabilityAudit.reachableActionKeypaths(surface), newRoleActions.union([
            action(GroupEntityContract.newRoleRoleSet), action(GroupEntityContract.newRoleCohortSet),
        ]))
    }

    /// Was found 2026-12-04: «Venter på godkjenning» was shown only when
    /// `group.state.hasProposals` was true at root scope, so a renderer that
    /// passes no root value (CellApple's `SkeletonView`, which Binding uses)
    /// never showed approve and reject. Now every pending proposal is a card
    /// in the list, the heading is in the first card (`first`, an item
    /// condition), and nothing on the surface waits for root data.
    func testTheOwnerSurfaceHidesNoWayInWithoutRootData() throws {
        let surface = try skeleton(.owner)
        let findings = SkeletonReachabilityAudit.audit(surface, requiredActionKeypaths: ownerActions)
        XCTAssertEqual(findings, [])
        XCTAssertEqual(
            SkeletonReachabilityAudit.reachableActionKeypaths(surface),
            ownerActions.union([action(GroupEntityContract.agreementTemplateSet)]))
        // No condition on the surface is at root scope.
        let data = try GroupSurfaceConfiguration.skeletonData(.owner, for: try definition())
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("\"scope\": \"root\""), "a condition reads root data")
        XCTAssertFalse(text.contains("group.state.hasProposals"))
        // The heading is in the first card only.
        let heading = SkeletonVisibilityRule(when: SkeletonCondition(scope: .item, keypath: "first", equals: .bool(true)))
        XCTAssertTrue(text.contains("\"keypath\": \"first\""))
        XCTAssertTrue(heading.isVisible(item: .object(["first": .bool(true)])))
        XCTAssertFalse(heading.isVisible(item: .object(["first": .bool(false)])))
    }

    func testTheOwnerSurfaceHidesNoWayInWhereTheRendererHasRootData() throws {
        let findings = SkeletonReachabilityAudit.audit(
            try skeleton(.owner), context: withRootData, requiredActionKeypaths: ownerActions)
        XCTAssertEqual(findings, [])
    }

    /// Was found 2026-12-04: the pickers carried only `selectionStateKeypath`
    /// (a `state.…` key, which the cell takes no set on), so a choice reached
    /// no key of the cell. Each now names the cell's set key for it
    /// (`selectionActionKeypath`), reachable without root data, and sends
    /// the chosen item's id, which the key takes bare.
    func testEveryPickerSetsItsChoiceThroughAKeyOfTheCell() throws {
        var found: [String: String] = [:]
        for surface in GroupSurface.allCases {
            let data = try GroupSurfaceConfiguration.skeletonData(surface, for: try definition())
            var here: [String: String] = [:]
            collectPickers(try JSONSerialization.jsonObject(with: data), into: &here)
            let reachable = SkeletonReachabilityAudit.reachableActionKeypaths(try skeleton(surface))
            for picker in here.values {
                XCTAssertTrue(reachable.contains(picker), "\(surface): \(picker) is not reachable without root data")
            }
            found.merge(here) { first, _ in first }
        }
        XCTAssertEqual(found, pickerActions)
        for key in pickerActions.values {
            XCTAssertTrue(GroupEntityContract.writeKeys.contains(String(key.dropFirst(prefix.count))), key)
        }
    }

    /// The picker's state keypath and action keypath, with item-id payload.
    private func collectPickers(_ node: Any, into found: inout [String: String]) {
        if let list = node as? [Any] {
            list.forEach { collectPickers($0, into: &found) }
            return
        }
        guard let object = node as? [String: Any] else { return }
        if let picker = object["Picker"] as? [String: Any] {
            XCTAssertEqual(picker["selectionPayloadMode"] as? String, "item_id")
            if let state = picker["selectionStateKeypath"] as? String {
                found[state] = picker["selectionActionKeypath"] as? String ?? "none"
            }
        }
        object.values.forEach { collectPickers($0, into: &found) }
    }

    /// Kjetil 2026-12-05: a time in the journal does not wrap onto two
    /// lines, and the text beside it starts at the same place in every row.
    /// Existing modifiers only: a fixed width (a fixed width does not shrink
    /// in a row) and one line.
    func testTheJournalTimeHasAFixedColumnAndOneLine() throws {
        let data = try GroupSurfaceConfiguration.skeletonData(.owner, for: try definition())
        var times: [[String: Any]] = []
        func walk(_ node: Any) {
            if let list = node as? [Any] { list.forEach(walk); return }
            guard let object = node as? [String: Any] else { return }
            if let text = object["Text"] as? [String: Any], text["keypath"] as? String == "when" {
                times.append(text["modifiers"] as? [String: Any] ?? [:])
            }
            object.values.forEach(walk)
        }
        walk(try JSONSerialization.jsonObject(with: data))
        XCTAssertEqual(times.count, 1)
        XCTAssertEqual(times.first?["width"] as? Double, 84)
        XCTAssertEqual(times.first?["lineLimit"] as? Int, 1)
    }

    /// The moderators' actions (`membership.admit`, `membership.revoke` and
    /// their approvals) live in the membership cell. No group surface
    /// reaches into them: there is no surface for moderators yet, and the
    /// holder's «Mine roller», which reads the membership cell by `myRole`,
    /// offers no action at all.
    func testNoGroupSurfaceIsAWayIntoTheMembershipCell() throws {
        // Every action a surface reaches, with or without root data, is read
        // through the group cell's own label: none is under the membership
        // cell's label, `myRole`, the vault's or any other.
        let membership = GroupMembershipContract.label + "."
        let holder = GroupMembershipContract.holderLabel + "."
        for surface in GroupSurface.allCases {
            for context in [SkeletonReachabilityContext(), withRootData, .row] {
                let reachable = SkeletonReachabilityAudit.reachableActionKeypaths(try skeleton(surface), context: context)
                for found in reachable {
                    XCTAssertFalse(found.hasPrefix(membership), "\(surface): \(found) is under the membership cell's label")
                    XCTAssertFalse(found.hasPrefix(holder), "\(surface): \(found) is under \(holder)")
                    XCTAssertTrue(found.hasPrefix(prefix), "\(surface): \(found) is not under \(GroupEntityContract.label)")
                }
                if surface == .myRoles { XCTAssertEqual(reachable, [], "«Mine roller» offers an action") }
            }
        }
        XCTAssertEqual(GroupSurface.allCases, [.owner, .newRole, .myRoles], "a new surface must be audited here")
    }

    /// «Mine roller» (approved `min-rolle.v2.json`, built by
    /// `GroupSurfaceConfiguration.make(.myRoles, for:)`) reads the
    /// membership cell by the label `myRole` (`myRoleReference`) and nothing
    /// else, and offers no action. «Brukes av: …» is shown only for a row
    /// that carries `usedBy`: no source knows which cells use a role, so the
    /// membership cell's `state` carries none and the line is not shown
    /// (Kjetil 2026-12-05). «Rollen er trukket tilbake» and the note are
    /// the row of `myRole.state.revokedNotes` (none when nothing is
    /// revoked), so a renderer without root data (CellApple) shows them
    /// too. It was found 2026-12-05 gated on `myRole.state.hasRevoked` at
    /// root scope, and a holder there was never told why a role stopped
    /// working.
    func testMineRollerReadsOnlyTheHoldersStateAndShowsUsedByOnlyWithData() throws {
        let data = try GroupSurfaceConfiguration.skeletonData(.myRoles, for: try definition())
        XCTAssertEqual(data, try Data(contentsOf: FixtureGroup.fixtureURL("min-rolle.v2.json")))
        let element = try skeleton(.myRoles)
        for context in [SkeletonReachabilityContext(), withRootData, .row] {
            XCTAssertEqual(SkeletonReachabilityAudit.reachableActionKeypaths(element, context: context), [])
        }
        var reads = Set<String>()
        var usedBy: [String: Any]?
        func walk(_ node: Any, inRow: Bool) {
            if let list = node as? [Any] { list.forEach { walk($0, inRow: inRow) }; return }
            guard let object = node as? [String: Any] else { return }
            if let text = object["Text"] as? [String: Any], let keypath = text["keypath"] as? String {
                if inRow == false { reads.insert(keypath) }
                if keypath == "usedBy" { usedBy = text["modifiers"] as? [String: Any] }
            }
            if let list = object["List"] as? [String: Any] {
                if let keypath = list["keypath"] as? String { reads.insert(keypath) }
                if let row = list["flowElementSkeleton"] { walk(row, inRow: true) }
                return
            }
            for (key, value) in object where key != "visibility" { walk(value, inRow: inRow) }
        }
        walk(try JSONSerialization.jsonObject(with: data), inRow: false)
        XCTAssertEqual(reads, ["myRole.state.roles", "myRole.state.revokedNotes"])
        XCTAssertTrue(reads.allSatisfy { $0.hasPrefix(GroupMembershipContract.holderLabel + "." + GroupMembershipContract.state + ".") })

        let rule = try JSONDecoder().decode(
            SkeletonVisibilityRule.self,
            from: try JSONSerialization.data(withJSONObject: try XCTUnwrap(usedBy?["visibility"])))
        XCTAssertFalse(rule.isVisible(item: .object(["title": .string("Forsker"), "status": .string("gyldig")])))
        XCTAssertTrue(rule.isVisible(item: .object(["title": .string("Forsker"), "usedBy": .string("Brukes av: X")])))

        // Nothing is hidden behind root data, and no condition reads it.
        XCTAssertEqual(SkeletonReachabilityAudit.audit(element), [])
        XCTAssertEqual(SkeletonReachabilityAudit.audit(element, context: withRootData), [])
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("\"scope\": \"root\""), "a condition reads root data")
        XCTAssertFalse(text.contains("hasRevoked"))
    }
}
