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
//   the owner surface hides one section: the pending proposals, gated on
//   root data a renderer without root data never has (pinned as found)
//                                          testTheOwnerSurfaceHidesOnlyThePendingProposalsWithoutRootData
//   with root data, nothing on the owner surface is hidden
//                                          testTheOwnerSurfaceHidesNoWayInWhereTheRendererHasRootData
//   the three pickers name no action: choosing a role, a cohort or a
//   template reaches no set key of the cell (pinned as found)
//                                          testThePickersReachNoSetKeyOfTheCell
//   no group surface is a way into the membership cell
//                                          testNoGroupSurfaceIsAWayIntoTheMembershipCell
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

    func testEveryActionThePurposeNamesIsOnAGroupSurface() throws {
        let owner = SkeletonReachabilityAudit.reachableActionKeypaths(try skeleton(.owner), context: withRootData)
        let newRole = SkeletonReachabilityAudit.reachableActionKeypaths(try skeleton(.newRole), context: withRootData)
        XCTAssertEqual(owner, ownerActions, "the owner surface")
        XCTAssertEqual(newRole, newRoleActions, "«Gi rolle»")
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
        XCTAssertEqual(SkeletonReachabilityAudit.reachableActionKeypaths(surface), newRoleActions)
    }

    /// Found 2026-12-04, pinned until the owner decides: the section «Venter
    /// på godkjenning» is shown only when `group.state.hasProposals` is true,
    /// a condition at root scope. A renderer that passes no root value
    /// (CellApple's `SkeletonView`, which Binding uses; `PortholeViewModel`
    /// never sets `skeletonRootData`) can never show it, so approve and
    /// reject are lost there. Changing the approved skeleton is a G1-GUI
    /// change. When it is changed, this test fails: replace it with
    /// `audit(...) == []` for the owner surface.
    func testTheOwnerSurfaceHidesOnlyThePendingProposalsWithoutRootData() throws {
        let surface = try skeleton(.owner)
        let findings = SkeletonReachabilityAudit.audit(surface, requiredActionKeypaths: ownerActions)
        let hidden = findings.filter { $0.kind == .unreachableAtRootScope }
        XCTAssertEqual(hidden.count, 1, "\(findings)")
        XCTAssertTrue(hidden.first?.detail.contains("group.state.hasProposals") == true, "\(findings)")
        XCTAssertEqual(Set(hidden.first?.lostActionKeypaths ?? []),
                       Set([GroupEntityContract.proposalApprove, GroupEntityContract.proposalReject].map(action)))
        XCTAssertEqual(
            Set(findings.filter { $0.kind == .missingRequiredAction }.flatMap(\.lostActionKeypaths)),
            Set([GroupEntityContract.proposalApprove, GroupEntityContract.proposalReject].map(action))
        )
        XCTAssertEqual(findings.count, 3, "one hidden section and the two actions it takes with it: \(findings)")
        XCTAssertEqual(
            SkeletonReachabilityAudit.reachableActionKeypaths(surface),
            ownerActions.subtracting([GroupEntityContract.proposalApprove, GroupEntityContract.proposalReject].map(action))
        )
    }

    func testTheOwnerSurfaceHidesNoWayInWhereTheRendererHasRootData() throws {
        let findings = SkeletonReachabilityAudit.audit(
            try skeleton(.owner), context: withRootData, requiredActionKeypaths: ownerActions)
        XCTAssertEqual(findings, [])
    }

    /// Found 2026-12-04, pinned until the owner decides: the pickers for
    /// role, cohort and agreement template carry only `selectionStateKeypath`
    /// (a `state.…` key, which the cell does not take a set on) and no
    /// `selectionActionKeypath`, so the set keys the cell offers for them are
    /// on no surface. `GroupEntityCellSurfaceTests` already says the
    /// approved skeletons name no key to set for a picker.
    func testThePickersReachNoSetKeyOfTheCell() throws {
        let pickerKeys = Set([
            GroupEntityContract.newRoleRoleSet, GroupEntityContract.newRoleCohortSet,
            GroupEntityContract.agreementTemplateSet,
        ].map(action))
        for surface in GroupSurface.allCases {
            let reachable = SkeletonReachabilityAudit.reachableActionKeypaths(try skeleton(surface), context: withRootData)
            XCTAssertTrue(reachable.isDisjoint(with: pickerKeys), "\(surface): \(reachable.intersection(pickerKeys))")
        }
        for key in [
            GroupEntityContract.newRoleRoleSet, GroupEntityContract.newRoleCohortSet,
            GroupEntityContract.agreementTemplateSet,
        ] {
            XCTAssertTrue(GroupEntityContract.writeKeys.contains(key), "\(key) is still a key the cell answers")
        }
    }

    /// The moderators' actions (`membership.admit`, `membership.revoke` and
    /// their approvals) live in the membership cell. No group surface
    /// reaches into it: there is no surface for the membership cell yet.
    func testNoGroupSurfaceIsAWayIntoTheMembershipCell() throws {
        // Every action a surface reaches, with or without root data, is read
        // through the group cell's own label: none is under the membership
        // cell's label, the vault's or any other.
        let membership = GroupMembershipContract.label + "."
        for surface in GroupSurface.allCases {
            for context in [SkeletonReachabilityContext(), withRootData, .row] {
                let reachable = SkeletonReachabilityAudit.reachableActionKeypaths(try skeleton(surface), context: context)
                for found in reachable {
                    XCTAssertFalse(found.hasPrefix(membership), "\(surface): \(found) is under the membership cell's label")
                    XCTAssertTrue(found.hasPrefix(prefix), "\(surface): \(found) is not under \(GroupEntityContract.label)")
                }
            }
        }
        XCTAssertEqual(GroupSurface.allCases, [.owner, .newRole], "a new surface must be audited here")
    }
}
