// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
import CellBaseTestSupport
@_spi(Testing) @_spi(CellRuntimeRecovery) @testable import CellBase

// PDD informasjonssystemer-gruppeentitet, G3 (acceptance).
//
// Drives the real group cell through the scenarios of the approved v2 images
// and writes the state the surfaces bind to, so the approved skeletons can be
// rendered with what the cell says instead of hand-written states. Writes
// nothing and is skipped unless HAVEN_WRITE_ACCEPT_STATES=1:
//
//    HAVEN_WRITE_ACCEPT_STATES=1 HAVEN_ACCEPT_STATES_DIR=<dir> swift test --filter GroupAcceptStatesWriterTests
//
// Files in <dir> (default /home/user/cpwt/ge-gate/accept-states):
//   gruppe-tilstander.faktisk.json    gruppe-forslag, gruppe-eier-fylt as { group: { state } }
//   gi-rolle-tilstander.faktisk.json  gi-rolle as { group: { state } } (state.newRole is the draft)
//   credentials-mine.faktisk.json     what credentials.mine answers a holder
//   min-rolle-tilstander.faktisk.json min-rolle-gyldig (Sara), min-rolle-trukket (Testkonto 3) as
//                                     { myRole: { state } }, state being what the membership cell's
//                                     `state` answers the holder (label myRole)
//   skeleton-owner.faktisk.json, skeleton-new-role.faktisk.json, skeleton-my-roles.faktisk.json
//                                     the skeletons CellBase builds for the group's surfaces
//   scenario.faktisk.json             the test clock at each step
//
// Times are the test clock's: the group is created 2026-12-02 12:00 UTC.

final class GroupAcceptStatesWriterTests: GroupEntityCellTestCase {
    private var steps: [[String: Any]] = []

    private var outputDirectory: URL {
        let path = ProcessInfo.processInfo.environment["HAVEN_ACCEPT_STATES_DIR"] ?? "/home/user/cpwt/ge-gate/accept-states"
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// A ValueType as plain JSON. Bytes are base64.
    private func plain(_ value: ValueType) throws -> Any {
        switch value {
        case .object(let object):
            var result: [String: Any] = [:]
            for (key, entry) in object {
                result[key] = try plain(entry)
            }
            return result
        case .list(let list): return try list.map(plain)
        case .string(let text): return text
        case .bool(let flag): return flag
        case .integer(let number), .number(let number): return number
        case .float(let number): return number
        case .data(let data): return data.base64EncodedString()
        case .null: return NSNull()
        default: throw GroupEntityTestFailure(what: "not plain JSON: \(value)")
        }
    }

    private func write(_ object: Any, _ name: String) throws {
        let options: JSONSerialization.WritingOptions = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        var data = try JSONSerialization.data(withJSONObject: object, options: options)
        data.append(0x0A)
        try data.write(to: outputDirectory.appendingPathComponent(name), options: .atomic)
    }

    private func step(_ what: String, minutes: Double = 1) {
        clock.now = clock.now.addingTimeInterval(minutes * 60)
        steps.append(["at": IdentityLinkProtocolService.iso8601(clock.now), "step": what])
    }

    private func surfaceState(_ group: GroupEntityCell, as requester: Identity) async throws -> Any {
        ["group": ["state": try plain(.object(try await groupState(group, as: requester)))]]
    }

    private func roleProposal(
        _ subject: Identity, _ role: String, by proposer: Identity, in stage: GroupStage
    ) async throws -> String {
        let created = try await createProposal(
            try roleRequest(subject: subject, role: role, cohort: "MasterHAVEN26", validUntil: "2027-06-30T00:00:00Z"),
            in: stage.group, as: proposer)
        let decided = try await decide(created, in: stage.group, as: proposer)
        guard decided[Proposal.status] == .string("signed"), case .string(let id)? = decided[Proposal.resultRef] else {
            throw GroupEntityTestFailure(what: "the role was not signed: \(decided)")
        }
        return id
    }

    func testWriteAcceptStates() async throws {
        guard ProcessInfo.processInfo.environment["HAVEN_WRITE_ACCEPT_STATES"] == "1" else {
            throw XCTSkip("Set HAVEN_WRITE_ACCEPT_STATES=1 to write the G3 acceptance states.")
        }
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

        let ola = await identity("student:ola", displayName: "Ola Student")
        // Ola is found by Ola's own HAVEN identity id, as CellScaffold's
        // directory finds a recipient: the id typed is the identity the
        // resolved line names (whose suffix is from its did:key). No source
        // knows group invitations, so the directory says nothing about one.
        let olaReference = ola.uuid
        recipientResolver = StubRecipientResolver(table: [olaReference: try descriptor(ola)])
        let stage = try await makeGroupStage(founderNames: ["Kjetil"])
        steps.append(["at": IdentityLinkProtocolService.iso8601(clock.now), "step": "group created, Kjetil the only owner"])
        let (group, kjetil) = (stage.group, stage.founder)
        let petter = await identity("owner:petter", displayName: "Petter Nielsen")
        let sara = await identity("member:sara", displayName: "Sara Nilsen")
        let test3 = await identity("member:test3", displayName: "Testkonto 3")

        // gruppe-forslag: Sara is a researcher, and Kjetil proposes Petter.
        step("Kjetil gives Sara Nilsen the role Forsker, MasterHAVEN26, and approves", minutes: 4)
        _ = try await roleProposal(sara, TestRole.researcher, by: kjetil, in: stage)
        step("Kjetil proposes Petter Nielsen as owner (owner.propose)", minutes: 6)
        let addOwner = try created(
            from: try await group.set(
                keypath: GroupEntityContract.ownerPropose,
                value: .object([Proposal.subject: descriptorObject(try descriptor(petter))]),
                requester: kjetil),
            "owner.propose")
        let forslag = try await surfaceState(group, as: kjetil)

        // gi-rolle: Kjetil fills in the new-role draft through its setters.
        step("Kjetil fills in Gi rolle: Ola's identity id, Student, MasterHAVEN26, 30.06.2027")
        _ = try await group.set(keypath: GroupEntityContract.roleNew, value: .object([:]), requester: kjetil)
        _ = try await group.set(keypath: GroupEntityContract.newRoleRecipientSet, value: .string(olaReference), requester: kjetil)
        _ = try await group.set(keypath: GroupEntityContract.newRoleRoleSet, value: .string(TestRole.student), requester: kjetil)
        _ = try await group.set(
            keypath: GroupEntityContract.newRoleCohortSet,
            value: .object([GroupEntityCell.DraftField.id: .string("MasterHAVEN26")]), requester: kjetil)
        _ = try await group.set(
            keypath: GroupEntityContract.newRoleValidUntilSet, value: .string("30.06.2027"), requester: kjetil)
        let giRolle = try await surfaceState(group, as: kjetil)
        _ = try await group.set(keypath: GroupEntityContract.newRoleCancel, value: .object([:]), requester: kjetil)

        // gruppe-eier-fylt: Petter becomes an owner, three roles are given
        // and one is revoked.
        step("Kjetil approves Petter Nielsen as owner (policy v2)", minutes: 60 * 20)
        let signed = try await decide(addOwner, in: group, as: kjetil)
        XCTAssertEqual(signed[Proposal.status], .string("signed"))
        let petterAdmitted = await admit(petter, to: group)
        XCTAssertEqual(petterAdmitted, .signed)
        step("Kjetil gives Sara Nilsen the role Student", minutes: 30)
        _ = try await roleProposal(sara, TestRole.student, by: kjetil, in: stage)
        step("Petter gives Ola Student the role Student", minutes: 43)
        _ = try await roleProposal(ola, TestRole.student, by: petter, in: stage)
        step("Petter gives Testkonto 3 the role Student", minutes: 10)
        let test3Role = try await roleProposal(test3, TestRole.student, by: petter, in: stage)
        step("Petter revokes the role of Testkonto 3 (role.revoke) and approves", minutes: 15)
        let revoke = try created(
            from: try await group.set(
                keypath: GroupEntityContract.roleRevoke, value: .object([GroupEntityCell.DraftField.id: .string(test3Role)]),
                requester: petter),
            "role.revoke")
        let revoked = try await decide(revoke, in: group, as: petter)
        XCTAssertEqual(revoked[Proposal.status], .string("signed"))
        let eierFylt = try await surfaceState(group, as: kjetil)

        // What a holder can read of their own roles (credentials.mine on the
        // group cell), and "Mine roller" as the membership cell answers it:
        // the holder signs an Agreement for `state` and reads it.
        let membership = try await membershipCell(stage)
        var mine: [String: Any] = [:]
        var myRole: [String: Any] = [:]
        for (name, surface, holder) in [("Sara Nilsen", "min-rolle-gyldig", sara), ("Testkonto 3", "min-rolle-trukket", test3)] {
            do {
                let answer = try await group.get(keypath: GroupEntityContract.credentialsMine, requester: holder)
                mine[name] = try plain(answer)
                let agreement = Agreement(owner: membership.storedOwnerIdentity)
                agreement.name = "Mine roller"
                agreement.grants = [Grant(keypath: GroupMembershipContract.state, permission: "r---")]
                agreement.conditions = [GroupMembershipCell.admissionCondition]
                agreement.duration = 60 * 60
                let signed = await membership.addAgreement(agreement, for: holder)
                guard signed == .signed else {
                    throw GroupEntityTestFailure(what: "the holder got no Agreement for state: \(signed)")
                }
                let state = try await membership.get(keypath: GroupMembershipContract.state, requester: holder)
                guard case .object(let object) = answer, object["state"] == state else {
                    throw GroupEntityTestFailure(what: "state differs from credentials.mine's state: \(state)")
                }
                myRole[surface] = ["myRole": ["state": try plain(state)]]
            } catch {
                mine[name] = ["error": String(describing: error)]
            }
        }

        try write(["gruppe-forslag": forslag, "gruppe-eier-fylt": eierFylt], "gruppe-tilstander.faktisk.json")
        try write(["gi-rolle": giRolle], "gi-rolle-tilstander.faktisk.json")
        try write(mine, "credentials-mine.faktisk.json")
        try write(myRole, "min-rolle-tilstander.faktisk.json")
        try write(steps, "scenario.faktisk.json")
        try GroupSurfaceConfiguration.skeletonData(.owner, for: stage.definition)
            .write(to: outputDirectory.appendingPathComponent("skeleton-owner.faktisk.json"), options: .atomic)
        try GroupSurfaceConfiguration.skeletonData(.newRole, for: stage.definition)
            .write(to: outputDirectory.appendingPathComponent("skeleton-new-role.faktisk.json"), options: .atomic)
        try GroupSurfaceConfiguration.skeletonData(.myRoles, for: stage.definition)
            .write(to: outputDirectory.appendingPathComponent("skeleton-my-roles.faktisk.json"), options: .atomic)
    }
}
