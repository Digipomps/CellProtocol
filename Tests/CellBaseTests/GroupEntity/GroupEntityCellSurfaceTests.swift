// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
import CellBaseTestSupport
@_spi(Testing) @_spi(CellRuntimeRecovery) @testable import CellBase

// PDD informasjonssystemer-gruppeentitet, WP11, design §2 and §8.
// test.ge.owner-surface: the keys the approved skeletons call exist on the
// group cell under the owners' contract, the thin wrapper keys build the same
// proposals `proposal.create` builds, what an owner is filling in is that
// owner's own and is never stored, and the state a new group shows has the
// shape the fixture says.

extension GroupEntityCellTests {
    private typealias DraftField = GroupEntityCell.DraftField

    private func fixtureURL(_ name: String) throws -> URL {
        FixtureGroup.fixtureURL(name)
    }

    /// The fixture group as its cells find it in the table.
    private func bound(_ stage: GroupStage) throws -> GroupEntityCell.Bound {
        GroupEntityCell.Bound(
            entry: try XCTUnwrap(resolver.groupTable.entry(for: stage.definition.anchor)),
            context: try XCTUnwrap(resolver.groupTable.hostContext))
    }

    private func skeleton(_ name: String) throws -> Any {
        try JSONSerialization.jsonObject(with: try Data(contentsOf: try fixtureURL(name)))
    }

    /// The keypaths a skeleton sets: what a Button calls and what a
    /// TextField writes to. Everything else it names is read.
    private func keypaths(in node: Any, actions: inout Set<String>, reads: inout Set<String>) {
        if let list = node as? [Any] {
            for element in list {
                keypaths(in: element, actions: &actions, reads: &reads)
            }
            return
        }
        guard let object = node as? [String: Any] else { return }
        for (key, value) in object {
            if key == "Button", let button = value as? [String: Any], let keypath = button["keypath"] as? String {
                actions.insert(keypath)
                if let rest = button["modifiers"] {
                    keypaths(in: rest, actions: &actions, reads: &reads)
                }
                continue
            }
            if let text = value as? String {
                if key == "targetKeypath" || key == "selectionActionKeypath" {
                    actions.insert(text)
                } else if ["keypath", "sourceKeypath", "selectionStateKeypath"].contains(key) {
                    reads.insert(text)
                }
                continue
            }
            keypaths(in: value, actions: &actions, reads: &reads)
        }
    }

    private func value(at path: [String], in object: Object) -> ValueType? {
        var current: ValueType = .object(object)
        for part in path {
            guard case .object(let next) = current, let found = next[part] else { return nil }
            current = found
        }
        return current
    }

    private func setDraft(
        _ key: String,
        _ value: ValueType,
        in group: GroupEntityCell,
        as requester: Identity
    ) async throws -> Object {
        guard case .object(let object)? = try await group.set(keypath: key, value: value, requester: requester) else {
            throw GroupEntityTestFailure(what: "\(key) did not answer the draft")
        }
        return object
    }

    private func newRole(_ group: GroupEntityCell, as requester: Identity) async throws -> Object {
        guard case .object(let object)? = try await groupState(group, as: requester)[GroupState.newRole] else {
            throw GroupEntityTestFailure(what: "state carries no newRole")
        }
        return object
    }

    private func createdProposal(_ result: ValueType?) throws -> OrganizationActionProposal {
        guard case .object(let object)? = result,
              case .data(let proposalJSON)? = object[Proposal.proposalJSON] else {
            throw GroupEntityTestFailure(what: "no proposal was answered: \(String(describing: result))")
        }
        return try JSONDecoder().decode(OrganizationActionProposal.self, from: proposalJSON)
    }

    private func created(_ result: ValueType?) throws -> CreatedProposal {
        let proposal = try createdProposal(result)
        return CreatedProposal(
            proposalID: proposal.proposalID,
            proposalHash: try proposal.proposalHash(),
            proposal: proposal,
            summary: proposal.payloadSummary,
            rule: nil,
            expiresAt: proposal.expiresAt
        )
    }

    private func nextPolicy(_ group: GroupEntityCell, _ proposal: OrganizationActionProposal) throws -> GovernancePolicy {
        let record = try XCTUnwrap(group.currentLog.records.first { $0.proposal.proposalID == proposal.proposalID })
        return try JSONDecoder().decode(GovernancePolicy.self, from: record.payloadJSON)
    }

    // MARK: The approved skeletons

    func testEveryActionKeypathInTheApprovedSkeletonsHasACellKey() async throws {
        let stage = try await makeGroupStage()
        let (group, founder) = (stage.group, stage.founder)
        let prefix = GroupEntityContract.label + "."

        var actions = Set<String>()
        var reads = Set<String>()
        var perFile: [String: Set<String>] = [:]
        for file in ["gruppe.v2.json", "gi-rolle.v2.json"] {
            var found = Set<String>()
            keypaths(in: try skeleton(file), actions: &found, reads: &reads)
            perFile[file] = found
            actions.formUnion(found)
        }
        // The walk found what the approved skeletons hold, no less.
        XCTAssertEqual(perFile["gruppe.v2.json"], [
            "group.proposal.approve", "group.proposal.reject", "group.owner.propose",
            "group.agreement.propose", "group.role.revoke", "group.role.new",
            "group.agreement.template.set",
        ])
        XCTAssertEqual(perFile["gi-rolle.v2.json"], [
            "group.newRole.recipient.set", "group.newRole.validUntil.set",
            "group.newRole.submit", "group.newRole.cancel",
            "group.newRole.role.set", "group.newRole.cohort.set",
        ])

        let manifest = try await group.exploreManifest(requester: stage.cellOwner)
        let operations = Set(manifest.operations.map { "\($0.method):\($0.key)" })
        let granted = Set(group.agreementTemplate.grants.map { "\($0.permission.permissionString):\($0.keypath)" })
        for action in actions.sorted() {
            XCTAssertTrue(action.hasPrefix(prefix), "\(action) is not under the label \(GroupEntityContract.label)")
            let key = String(action.dropFirst(prefix.count))
            XCTAssertTrue(operations.contains("set:\(key)"), "\(action): the cell has no set key \(key)")
            XCTAssertTrue(granted.contains("-w--:\(key)"), "\(action): the owners' contract has no grant on \(key)")
            XCTAssertTrue(GroupEntityContract.writeKeys.contains(key), "\(action): \(key) is not in the contract")
        }
        // Each of the three pickers names the key that sets its choice
        // (`selectionActionKeypath`, Kjetil 2026-12-05): checked above with
        // the other actions, and here once more by name.
        for key in [
            GroupEntityContract.agreementTemplateSet,
            GroupEntityContract.newRoleRoleSet,
            GroupEntityContract.newRoleCohortSet,
        ] {
            XCTAssertTrue(actions.contains(prefix + key), "no picker sets \(key)")
            XCTAssertTrue(operations.contains("set:\(key)"), "the cell has no set key \(key)")
            XCTAssertTrue(granted.contains("-w--:\(key)"), "the owners' contract has no grant on \(key)")
        }
        // Every key the template grants is one the cell answers, and every
        // operation has a described input and result.
        for key in GroupEntityContract.writeKeys {
            XCTAssertTrue(operations.contains("set:\(key)"), "granted and not answered: \(key)")
        }
        for key in GroupEntityContract.readKeys + GroupEntityContract.openKeys {
            XCTAssertTrue(operations.contains("get:\(key)"), "not answered: \(key)")
        }
        XCTAssertEqual(
            Set(group.agreementTemplate.grants.map(\.keypath)),
            Set(GroupEntityContract.readKeys + GroupEntityContract.writeKeys + [GroupEntityCell.feedKey]),
            "the keys, and the flow the owners hear"
        )
        XCTAssertTrue(manifest.operations.allSatisfy { $0.returnType != "unknown" })

        // What the skeletons read is under the root key `state`, and a group
        // that is ready carries every one of those fields. Keypaths without
        // the label are fields of a list row.
        let state = try await groupState(group, as: founder)
        let stateReads = reads.filter { $0.hasPrefix(prefix) }
        XCTAssertFalse(stateReads.isEmpty)
        for read in stateReads.sorted() {
            let path = read.dropFirst(prefix.count).split(separator: ".").map(String.init)
            XCTAssertEqual(path.first, GroupEntityContract.state, "\(read) is not read from state")
            XCTAssertNotNil(value(at: Array(path.dropFirst()), in: state), "state carries no \(read)")
        }
    }

    // MARK: Drafts

    func testNewRoleDraftIsPerRequesterAndSubmitBuildsTheRoleProposal() async throws {
        // The host's recipient directory knows one invitation code, and
        // that Ola has accepted it.
        let ola = await identity("student:ola", displayName: "Ola Student")
        recipientResolver = StubRecipientResolver(table: ["K7QX-2M": try descriptor(ola)], accepted: ["K7QX-2M": true])
        let stage = try await makeGroupStage(founderNames: ["kjetil", "petter"])
        let group = stage.group
        let (kjetil, petter) = (stage.founders[0], stage.founders[1])
        let olaShown = "Ola Student (identitet …\(GroupLabels.identitySuffix(of: try descriptor(ola)))), har akseptert invitasjonen"

        // A new draft is empty and offers the group's roles.
        let empty = try await setDraft(GroupEntityContract.roleNew, .object([:]), in: group, as: kjetil)
        XCTAssertEqual(empty[DraftField.recipient], .string(""))
        XCTAssertEqual(empty[DraftField.selectedRole], .null)
        XCTAssertEqual(empty[DraftField.preview], .string(""))
        XCTAssertEqual(rows(empty[DraftField.roles]).map { $0["id"] }, [
            .string(TestRole.student), .string(TestRole.researcher), .string(TestRole.supervisor),
        ])
        XCTAssertEqual(empty[DraftField.cohorts], .list([]))
        XCTAssertEqual(group.draftCount, 0, "an empty draft is not kept")

        // Kjetil fills in his: a text field sends the text bare, a picker
        // the id, and both may send an object.
        var draft = try await setDraft(GroupEntityContract.newRoleRecipientSet, .string(" K7QX-2M "), in: group, as: kjetil)
        XCTAssertEqual(draft[DraftField.recipient], .string("K7QX-2M"))
        XCTAssertEqual(draft[DraftField.recipientResolved], .string(olaShown))
        _ = try await setDraft(GroupEntityContract.newRoleRoleSet, .string(TestRole.student), in: group, as: kjetil)
        _ = try await setDraft(
            GroupEntityContract.newRoleCohortSet, .object([DraftField.id: .string("MasterHAVEN26")]), in: group, as: kjetil
        )
        draft = try await setDraft(
            GroupEntityContract.newRoleValidUntilSet, .object([DraftField.value: .string("30.06.2027")]), in: group, as: kjetil
        )
        XCTAssertEqual(draft[DraftField.selectedRole], .string(TestRole.student))
        XCTAssertEqual(draft[DraftField.selectedCohort], .string("MasterHAVEN26"))
        XCTAssertEqual(rows(draft[DraftField.cohorts]).map { $0["id"] }, [.string("MasterHAVEN26")])
        XCTAssertEqual(draft[DraftField.validUntil], .string("30.06.2027"))
        // The preview names Ola as the directory does (the line above it
        // says which identity), and ends with the fingerprint of the summary
        // the vault will make.
        guard case .string(let fingerprint)? = draft[DraftField.previewFingerprint] else {
            return XCTFail("the draft has no fingerprint: \(draft)")
        }
        XCTAssertEqual(draft[DraftField.preview], .string(
            "Informasjonssystemer bekrefter at Ola Student har rollen «Student» i kullet MasterHAVEN26, "
                + "gyldig til 30.06.2027. Beviset kan trekkes tilbake. Ref. \(fingerprint)."
        ))
        XCTAssertEqual(draft[DraftField.rule], .string(
            "Gi eller trekke rolle: én eier er nok. Du godkjenner med passkey, og hvelvet signerer."
        ))
        let kjetilSees = try await newRole(group, as: kjetil)
        XCTAssertEqual(kjetilSees, draft, "state shows the requester the draft the setters answered")

        // Petter sees nothing of it, and fills in his own.
        var petterSees = try await newRole(group, as: petter)
        XCTAssertEqual(petterSees, empty)
        _ = try await setDraft(GroupEntityContract.newRoleRecipientSet, .string("ukjent-kode"), in: group, as: petter)
        _ = try await setDraft(GroupEntityContract.newRoleRoleSet, .string(TestRole.researcher), in: group, as: petter)
        petterSees = try await newRole(group, as: petter)
        XCTAssertEqual(petterSees[DraftField.recipient], .string("ukjent-kode"))
        XCTAssertEqual(petterSees[DraftField.recipientResolved], .string("Fant ingen mottaker for denne referansen."))
        XCTAssertEqual(petterSees[DraftField.selectedRole], .string(TestRole.researcher))
        XCTAssertEqual(petterSees[DraftField.preview], .string(""), "no date, no preview")
        XCTAssertEqual(petterSees[DraftField.previewFingerprint], .null)
        let kjetilStill = try await newRole(group, as: kjetil)
        XCTAssertEqual(kjetilStill, draft, "another owner's draft changed this one")
        XCTAssertEqual(group.draftCount, 2)

        // What a field cannot hold is refused and the draft is left alone.
        await assertGroupError(.invalidPayload("role_unknown"), "a role the group does not give") {
            try await group.set(keypath: GroupEntityContract.newRoleRoleSet, value: .string("admin"), requester: kjetil)
        }
        await assertGroupError(.invalidPayload("validUntil_invalid"), "a date that does not exist") {
            try await group.set(keypath: GroupEntityContract.newRoleValidUntilSet, value: .string("31.02.2027"), requester: kjetil)
        }
        await assertGroupError(.invalidPayload("value_too_long"), "a recipient of 300 characters") {
            try await group.set(
                keypath: GroupEntityContract.newRoleRecipientSet,
                value: .string(String(repeating: "x", count: 300)),
                requester: kjetil
            )
        }
        await assertGroupError(.invalidPayload("value_missing"), "no value") {
            try await group.set(keypath: GroupEntityContract.newRoleRecipientSet, value: .object([:]), requester: kjetil)
        }
        await assertGroupError(.invalidPayload("payload_not_an_object"), "a number") {
            try await group.set(keypath: GroupEntityContract.newRoleRecipientSet, value: .integer(7), requester: kjetil)
        }
        await assertGroupError(.invalidPayload("payload_not_an_object"), "a bare string where no value is taken") {
            try await group.set(keypath: GroupEntityContract.newRoleSubmit, value: .string("ja"), requester: kjetil)
        }
        await assertGroupError(.refused("purpose_unknown"), "a draft field for an unknown purpose") {
            try await group.set(
                keypath: GroupEntityContract.newRoleCohortSet,
                value: .object([
                    DraftField.id: .string("2030"),
                    GroupEntityCell.purposeField: .string(GroupEntityContract.unknownPurpose),
                ]),
                requester: kjetil
            )
        }
        let unchanged = try await newRole(group, as: kjetil)
        XCTAssertEqual(unchanged, draft)

        // Petter's draft cannot be proposed: no date, and then a recipient
        // nobody knows. It is kept for him to correct.
        await assertGroupError(.invalidPayload("validUntil_missing"), "a draft without a date") {
            try await group.set(keypath: GroupEntityContract.newRoleSubmit, value: .object([:]), requester: petter)
        }
        _ = try await setDraft(GroupEntityContract.newRoleValidUntilSet, .string("2027-06-30T00:00:00Z"), in: group, as: petter)
        await assertGroupError(.refused("recipient_unknown"), "a draft for an unknown recipient") {
            try await group.set(keypath: GroupEntityContract.newRoleSubmit, value: .object([:]), requester: petter)
        }
        XCTAssertEqual(group.currentLog.records, [], "nothing was proposed")
        XCTAssertEqual(group.draftCount, 2)

        // Kjetil submits. It is the proposal `proposal.create` would build:
        // the vault's own, with the requester as proposer. Nothing is signed.
        let submitted = try created(
            try await group.set(keypath: GroupEntityContract.newRoleSubmit, value: .object([:]), requester: kjetil)
        )
        XCTAssertEqual(submitted.proposal.actionClass, OrganizationActionClass.roleIssue)
        XCTAssertEqual(submitted.proposal.proposer, try descriptor(kjetil))
        XCTAssertTrue(submitted.summary.contains(TestRole.student), submitted.summary)
        XCTAssertTrue(submitted.summary.contains("MasterHAVEN26"), submitted.summary)
        // The fingerprint the preview said is the one the approver is shown.
        XCTAssertEqual(GroupLabels.fingerprint(submitted.proposal.payloadSummary), fingerprint)
        XCTAssertEqual(group.currentLog.records.map(\.status), [.pending])
        XCTAssertEqual(group.currentLog.events.last?.kind, GroupProposalEventKind.created)
        XCTAssertEqual(group.currentLog.events.last?.actorUUID, kjetil.uuid)
        var journal = try await vaultJournalCount(stage)
        XCTAssertEqual(journal, .integer(1), "a submitted draft signs nothing")
        // dd.mm.yyyy is to the end of that day in Oslo.
        let held = try bound(stage)
        let until = try XCTUnwrap(GroupEntityCell.validUntilISO("30.06.2027", bound: held))
        XCTAssertEqual(GroupDefinition.date(until), ISO8601DateFormatter().date(from: "2027-06-30T21:59:59Z"))
        XCTAssertNil(GroupEntityCell.validUntilISO("30.6", bound: held))
        XCTAssertNil(GroupEntityCell.validUntilISO("31.02.2027", bound: held))
        XCTAssertEqual(GroupEntityCell.validUntilISO("2027-06-30T00:00:00Z", bound: held), "2027-06-30T00:00:00Z")

        // His draft is used up; Petter's is still Petter's.
        let afterSubmit = try await newRole(group, as: kjetil)
        XCTAssertEqual(afterSubmit, empty)
        let petterKeeps = try await newRole(group, as: petter)
        XCTAssertEqual(petterKeeps[DraftField.recipient], .string("ukjent-kode"))
        XCTAssertEqual(group.draftCount, 1)

        // An owner approves with a passkey, and the role is the drafted one.
        let decided = try await decide(submitted, in: group, as: kjetil)
        XCTAssertEqual(decided[Proposal.status], .string("signed"))
        journal = try await vaultJournalCount(stage)
        XCTAssertEqual(journal, .integer(2))
        let state = try await groupState(group, as: petter)
        let role = try XCTUnwrap(rows(state[GroupState.roles]).first)
        XCTAssertEqual(role["detail"], .string("Student · MasterHAVEN26 · gyldig til 30.06.2027 · gitt av kjetil"))
        // The cohort the group has now given a role in is offered to all.
        let offered = try await newRole(group, as: petter)
        XCTAssertEqual(rows(offered[DraftField.cohorts]).map { $0["id"] }, [.string("MasterHAVEN26")])

        // Cancelling clears the requester's own draft.
        let cancelled = try await setDraft(GroupEntityContract.newRoleCancel, .object([:]), in: group, as: petter)
        XCTAssertEqual(cancelled[DraftField.recipient], .string(""))
        XCTAssertEqual(cancelled[DraftField.selectedRole], .null)
        XCTAssertEqual(group.draftCount, 0)

        // Nothing of a draft was ever stored.
        let storedCell = try await storedGroupCell(uuid: group.uuid)
        let stored = String(decoding: try XCTUnwrap(storedCell.persistedLogData), as: UTF8.self)
        XCTAssertFalse(stored.contains("ukjent-kode"), "a draft reached storage")
        XCTAssertFalse(stored.contains("K7QX"), "a draft reached storage")
    }

    func testDraftKeysNeedAGroupThatExistsAndRevokeTakesARowID() async throws {
        // Before the group exists there is nothing to draft for.
        let stage = try await makeGroupStage(create: false)
        let (group, founder) = (stage.group, stage.founder)
        let admitted = await admit(founder, to: group)
        XCTAssertEqual(admitted, .signed)
        for key in GroupEntityContract.writeKeys
        where key != GroupEntityContract.genesisCreate && key.hasPrefix("proposal.") == false {
            await assertGroupError(.notReady(nil), "\(key) before genesis") {
                try await group.set(
                    keypath: key,
                    value: .object([
                        DraftField.id: .string(TestRole.student),
                        DraftField.value: .string("x"),
                        Proposal.recipient: .string("x"),
                    ]),
                    requester: founder
                )
            }
        }
        XCTAssertEqual(group.draftCount, 0)

        // `role.revoke` takes the id of a row in state.roles and proposes
        // what `proposal.create` proposes for it.
        try await createGroupThroughTheGroupCell(stage)
        let student = await identity("student:ada", displayName: "Ada")
        let issue = try await createProposal(try roleRequest(subject: student), in: group, as: founder)
        let issued = try await decide(issue, in: group, as: founder)
        var state = try await groupState(group, as: founder)
        let row = try XCTUnwrap(rows(state[GroupState.roles]).first)
        XCTAssertEqual(row["id"], issued[Proposal.resultRef])
        XCTAssertEqual(row["revocable"], .bool(true))

        await assertGroupError(.invalidPayload("id_missing"), "role.revoke without a row") {
            try await group.set(keypath: GroupEntityContract.roleRevoke, value: .object([:]), requester: founder)
        }
        await assertGroupError(.refused("credential_unknown"), "role.revoke for a row that is not there") {
            try await group.set(keypath: GroupEntityContract.roleRevoke, value: .string("urn:uuid:finnes-ikke"), requester: founder)
        }
        let revocation = try created(
            try await group.set(
                keypath: GroupEntityContract.roleRevoke,
                value: .object([DraftField.id: row["id"] ?? .null]),
                requester: founder
            )
        )
        XCTAssertEqual(revocation.proposal.actionClass, OrganizationActionClass.roleRevoke)
        XCTAssertEqual(revocation.proposal.proposer, try descriptor(founder))
        var journal = try await vaultJournalCount(stage)
        XCTAssertEqual(journal, .integer(2), "the wrapper signs nothing")
        let decided = try await decide(revocation, in: group, as: founder)
        XCTAssertEqual(decided[Proposal.status], .string("signed"))
        journal = try await vaultJournalCount(stage)
        XCTAssertEqual(journal, .integer(3))
        state = try await groupState(group, as: founder)
        XCTAssertEqual(state[GroupState.rolesCount], .string("0 aktive, 1 trukket"))
    }

    // MARK: Amendments through the wrapper keys

    func testOwnerProposeAndAgreementProposeBuildTheNextPolicy() async throws {
        let stage = try await makeGroupStage()
        let (group, kjetil) = (stage.group, stage.founder)
        let petter = await identity("owner:petter", displayName: "Petter Nielsen")
        let current = try stage.definition.initialPolicy()

        // Petter is nobody here yet.
        let before = await admit(petter, to: group)
        XCTAssertEqual(before, .rejected)

        // owner.propose needs to know who. A reference needs the resolver.
        await assertGroupError(.invalidPayload("subject_missing"), "owner.propose with nobody") {
            try await group.set(keypath: GroupEntityContract.ownerPropose, value: .object([:]), requester: kjetil)
        }
        await assertGroupError(.refused("recipient_resolver_unavailable"), "owner.propose by reference with no resolver") {
            try await group.set(
                keypath: GroupEntityContract.ownerPropose,
                value: .object([Proposal.recipient: .string("PETTER-1")]),
                requester: kjetil
            )
        }
        await assertGroupError(.refused("duplicate_owner"), "owner.propose for someone who is an owner") {
            try await group.set(
                keypath: GroupEntityContract.ownerPropose,
                value: .object([Proposal.subject: self.descriptorObject(try self.descriptor(kjetil))]),
                requester: kjetil
            )
        }
        XCTAssertEqual(group.currentLog.records, [])

        // The cell builds version 2 from the policy in force: same id, next
        // version, the hash of the one it replaces, one more owner, the
        // same template.
        let addOwner = try created(
            try await group.set(
                keypath: GroupEntityContract.ownerPropose,
                value: .object([Proposal.subject: descriptorObject(try descriptor(petter))]),
                requester: kjetil
            )
        )
        XCTAssertEqual(addOwner.proposal.actionClass, OrganizationActionClass.policyAmend)
        XCTAssertEqual(addOwner.proposal.proposer, try descriptor(kjetil))
        let second = try nextPolicy(group, addOwner.proposal)
        XCTAssertEqual(second.policyID, current.policyID)
        XCTAssertEqual(second.version, current.version + 1)
        XCTAssertEqual(second.previousPolicyHash, try current.policyHash())
        XCTAssertEqual(second.owners, [try descriptor(kjetil), try descriptor(petter)])
        XCTAssertEqual(GroupEntityCell.templateID(of: second), OwnershipAgreement.rolesOneGovernanceAll.templateID)
        var journal = try await vaultJournalCount(stage)
        XCTAssertEqual(journal, .integer(1), "a proposal signs nothing")
        var state = try await groupState(group, as: kjetil)
        XCTAssertEqual(rows(state[GroupState.proposals]).first?["title"], .string("Legg til Petter Nielsen som eier (policy v2)"))

        // Governance needs every owner, and that is Kjetil alone.
        var decided = try await decide(addOwner, in: group, as: kjetil)
        XCTAssertEqual(decided[Proposal.status], .string("signed"))
        XCTAssertEqual(decided[Proposal.resultRef], .string("2"))
        let admitted = await admit(petter, to: group)
        XCTAssertEqual(admitted, .signed, "an owner of the policy in force is let in")
        state = try await groupState(group, as: petter)
        XCTAssertEqual(rows(state[GroupState.owners]).map { $0["name"] }, [.string("kjetil"), .string("Petter Nielsen")])

        // Nothing chosen, nothing to propose.
        await assertGroupError(.refused("nothing_to_amend"), "agreement.propose with no template chosen") {
            try await group.set(keypath: GroupEntityContract.agreementPropose, value: .object([:]), requester: kjetil)
        }
        await assertGroupError(.invalidPayload("templateID_unknown"), "a template that does not exist") {
            try await group.set(keypath: GroupEntityContract.agreementTemplateSet, value: .string("one-of-none"), requester: kjetil)
        }
        await assertGroupError(.invalidPayload("id_missing"), "agreement.template.set with no id") {
            try await group.set(keypath: GroupEntityContract.agreementTemplateSet, value: .object([:]), requester: kjetil)
        }

        // Kjetil chooses a template. It is his draft: Petter still sees the
        // one in force, and cannot propose Kjetil's choice.
        let chosen = try await group.set(
            keypath: GroupEntityContract.agreementTemplateSet,
            value: .object([GroupEntityCell.DraftField.id: .string(OwnershipAgreement.allTwo.templateID)]),
            requester: kjetil
        )
        XCTAssertEqual(chosen, .object([GroupState.selectedTemplate: .string(OwnershipAgreement.allTwo.templateID)]))
        state = try await groupState(group, as: kjetil)
        XCTAssertEqual(state[GroupState.selectedTemplate], .string(OwnershipAgreement.allTwo.templateID))
        XCTAssertEqual(rows(state[GroupState.agreement]).map { $0["requires"] }, [
            .string("én eier"), .string("alle eiere"),
        ], "choosing changes nothing in force")
        state = try await groupState(group, as: petter)
        XCTAssertEqual(state[GroupState.selectedTemplate], .string(OwnershipAgreement.rolesOneGovernanceAll.templateID))
        await assertGroupError(.refused("nothing_to_amend"), "agreement.propose by an owner who chose nothing") {
            try await group.set(keypath: GroupEntityContract.agreementPropose, value: .object([:]), requester: petter)
        }
        // Choosing the template in force again is choosing nothing.
        _ = try await group.set(
            keypath: GroupEntityContract.agreementTemplateSet,
            value: .string(OwnershipAgreement.rolesOneGovernanceAll.templateID),
            requester: kjetil
        )
        XCTAssertEqual(group.draftCount, 0)
        _ = try await group.set(
            keypath: GroupEntityContract.agreementTemplateSet,
            value: .string(OwnershipAgreement.allTwo.templateID),
            requester: kjetil
        )

        // Version 3: the same owners under the chosen template.
        let amend = try created(
            try await group.set(keypath: GroupEntityContract.agreementPropose, value: .object([:]), requester: kjetil)
        )
        let third = try nextPolicy(group, amend.proposal)
        XCTAssertEqual(third.policyID, current.policyID)
        XCTAssertEqual(third.version, 3)
        XCTAssertEqual(third.previousPolicyHash, try second.policyHash())
        XCTAssertEqual(third.owners, second.owners)
        XCTAssertEqual(GroupEntityCell.templateID(of: third), OwnershipAgreement.allTwo.templateID)
        XCTAssertEqual(group.draftCount, 0, "the choice is used up")
        state = try await groupState(group, as: kjetil)
        XCTAssertEqual(
            state[GroupState.selectedTemplate],
            .string(OwnershipAgreement.rolesOneGovernanceAll.templateID),
            "until it is signed the template in force is the selected one"
        )

        // Both owners must approve a change of the agreement.
        decided = try await decide(amend, in: group, as: kjetil)
        XCTAssertEqual(decided[Proposal.status], .string("pending"))
        decided = try await decide(amend, in: group, as: petter)
        XCTAssertEqual(decided[Proposal.status], .string("signed"))
        XCTAssertEqual(decided[Proposal.resultRef], .string("3"))
        journal = try await vaultJournalCount(stage)
        XCTAssertEqual(journal, .integer(3))
        state = try await groupState(group, as: petter)
        XCTAssertEqual(state[GroupState.selectedTemplate], .string(OwnershipAgreement.allTwo.templateID))
        XCTAssertEqual(rows(state[GroupState.agreement]).map { $0["requires"] }, [
            .string("to eiere"), .string("to eiere"),
        ])
        XCTAssertTrue(group.currentLog.isIntact())
        let awaited1 = try await storedLog(of: group)
        XCTAssertEqual(awaited1, group.currentLog)
    }

    // MARK: The approved v2 texts

    /// The rule line of the proposal in the approved v2 image
    /// `gruppe-forslag-*-v2.png` (PDD state `gruppe-forslag`,
    /// `gruppe-tilstander.v2.json`): Kjetil is the only owner and has
    /// proposed Petter Nielsen as a second owner. The image's expiry date is
    /// its own; the cell says the proposal's.
    static let v2ProposalRule = "Krever alle eiere, det er bare deg nå. Ingen har godkjent ennå. Utløper 25.11.2026."

    func testTheProposalRuleLineIsTheApprovedV2Text() async throws {
        let stage = try await makeGroupStage()
        let (group, kjetil) = (stage.group, stage.founder)
        let petter = await identity("owner:petter", displayName: "Petter Nielsen")
        let addOwner = try created(
            try await group.set(
                keypath: GroupEntityContract.ownerPropose,
                value: .object([Proposal.subject: descriptorObject(try descriptor(petter))]),
                requester: kjetil
            )
        )
        XCTAssertEqual(addOwner.expiresAt, "2026-12-09T12:00:00Z")
        var state = try await groupState(group, as: kjetil)
        var row = try XCTUnwrap(rows(state[GroupState.proposals]).first)
        XCTAssertEqual(
            row["rule"],
            .string(Self.v2ProposalRule.replacingOccurrences(of: "25.11.2026", with: "09.12.2026"))
        )
        XCTAssertEqual(row["ruleCode"], .string(GroupMessageCode.proposalRuleNoneApproved.rawValue))
        // «Only you» is said on the reader's own proposal line, not in the
        // agreement, which v2 shows as «alle eiere».
        XCTAssertEqual(rows(state[GroupState.agreement]).map { $0["requires"] }, [
            .string("én eier"), .string("alle eiere"),
        ])

        // With two owners it is not only Kjetil, and once one has approved
        // the count is said.
        let signed = try await decide(addOwner, in: group, as: kjetil)
        XCTAssertEqual(signed[Proposal.status], .string("signed"))
        let sara = await identity("owner:sara", displayName: "Sara Nilsen")
        let third = try created(
            try await group.set(
                keypath: GroupEntityContract.ownerPropose,
                value: .object([Proposal.subject: descriptorObject(try descriptor(sara))]),
                requester: kjetil
            )
        )
        let pending = try await decide(third, in: group, as: kjetil)
        XCTAssertEqual(pending[Proposal.status], .string("pending"))
        state = try await groupState(group, as: kjetil)
        row = try XCTUnwrap(rows(state[GroupState.proposals]).first)
        XCTAssertEqual(row["rule"], .string("Krever alle eiere. 1 har godkjent. Utløper 09.12.2026."))
        XCTAssertEqual(row["ruleCode"], .string(GroupMessageCode.proposalRule.rawValue))
    }

    func testTheProposalRuleLineInNeutralEnglish() async throws {
        let stage = try await makeGroupStage(definition: { parties in
            var draft = try self.makeDraft(parties)
            draft.locale = "en-US"
            return try GroupDefinition(validating: draft)
        })
        let (group, kjetil) = (stage.group, stage.founder)
        let petter = await identity("owner:petter", displayName: "Petter Nielsen")
        _ = try created(
            try await group.set(
                keypath: GroupEntityContract.ownerPropose,
                value: .object([Proposal.subject: descriptorObject(try descriptor(petter))]),
                requester: kjetil
            )
        )
        let state = try await groupState(group, as: kjetil)
        let row = try XCTUnwrap(rows(state[GroupState.proposals]).first)
        XCTAssertEqual(
            row["rule"],
            .string("Change policy or owners: needs all owners, which is only you now. Nobody has approved yet. Expires 2026-12-09.")
        )
    }

    // MARK: The state fixture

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
        default: throw GroupEntityTestFailure(what: "state carries a value that is not plain JSON: \(value)")
        }
    }

    func testStateMatchesTheGenesisFixture() async throws {
        let stage = try await makeGroupStage()
        let (group, founder) = (stage.group, stage.founder)
        var state = try await groupState(group, as: founder)

        // What differs from run to run is checked here and replaced by a
        // placeholder: identities and keys are generated per test.
        XCTAssertEqual(state[GroupState.sealHash], .string(try stage.definition.expectedSealHash().base64EncodedString()))
        state[GroupState.sealHash] = .string("<sealHash>")
        guard case .list(var owners)? = state[GroupState.owners], owners.count == 1,
              case .object(var owner) = owners[0] else {
            return XCTFail("state carries no owner row")
        }
        XCTAssertEqual(owner["id"], .string(founder.uuid))
        owner["id"] = .string("<founder uuid>")
        owners[0] = .object(owner)
        state[GroupState.owners] = .list(owners)

        let options: JSONSerialization.WritingOptions = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        let actual = String(
            decoding: try JSONSerialization.data(withJSONObject: try plain(.object(state)), options: options),
            as: UTF8.self
        )
        let fixture = try JSONSerialization.jsonObject(with: try Data(contentsOf: try fixtureURL("group-state.genesis.json")))
        let expected = String(decoding: try JSONSerialization.data(withJSONObject: fixture, options: options), as: UTF8.self)
        XCTAssertEqual(actual, expected, "the state of a new group is not the fixture's. Actual:\n\(actual)")

        // The same state read by the same owner again is the same.
        var again = try await groupState(group, as: founder)
        again[GroupState.sealHash] = .string("<sealHash>")
        again[GroupState.owners] = .list(owners)
        XCTAssertEqual(try canonicalJSON(ValueType.object(again)), try canonicalJSON(ValueType.object(state)))
    }

    // MARK: The approved v2 surfaces, from the cell (G3, #g3-rettinger)

    private func texts(_ value: ValueType?, _ key: String) -> [String] {
        rows(value).compactMap { row -> String? in
            if case .string(let text)? = row[key] { return text }
            return nil
        }
    }

    private func issue(
        _ subject: Identity, _ role: String, by owner: Identity, in group: GroupEntityCell
    ) async throws -> String {
        let created = try await createProposal(
            try roleRequest(subject: subject, role: role, cohort: "MasterHAVEN26", validUntil: "2027-06-30T00:00:00Z"),
            in: group, as: owner)
        let decided = try await decide(created, in: group, as: owner)
        guard decided[Proposal.status] == .string("signed"), case .string(let id)? = decided[Proposal.resultRef] else {
            throw GroupEntityTestFailure(what: "not signed: \(decided)")
        }
        return id
    }

    private func day(_ date: Date, _ pattern: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Europe/Oslo")
        formatter.dateFormat = pattern
        return formatter.string(from: date)
    }

    /// The owner surface says what v2 says, from the group's own records:
    /// holders by name (or identity suffix, never a DID), oldest role
    /// first, a revoked role with when and by whom, a policy and an owner
    /// "since" the vault signed them, a title per kind of policy change, and
    /// one journal line per decision.
    func testTheOwnerSurfaceSaysWhatTheApprovedV2Says() async throws {
        let stage = try await makeGroupStage(founderNames: ["Kjetil"])
        let (group, kjetil) = (stage.group, stage.founder)
        let petter = await identity("owner:petter", displayName: "Petter Nielsen")
        let sara = await identity("member:sara", displayName: "Sara Nilsen")
        let ola = await identity("student:ola", displayName: "Ola Student")
        let nameless = await identity("member:nameless", displayName: " ")

        clock.now = clock.now.addingTimeInterval(4 * 60)
        _ = try await issue(sara, TestRole.researcher, by: kjetil, in: group)
        clock.now = clock.now.addingTimeInterval(6 * 60)
        let proposedAt = clock.now
        let addPetter = try created(
            from: try await group.set(
                keypath: GroupEntityContract.ownerPropose,
                value: .object([Proposal.subject: descriptorObject(try descriptor(petter))]),
                requester: kjetil),
            "owner.propose")
        var state = try await groupState(group, as: kjetil)
        XCTAssertEqual(texts(state[GroupState.proposals], "title"), ["Legg til Petter Nielsen som eier (policy v2)"])
        guard case .string(let summary)? = rows(state[GroupState.proposals]).first?["summary"] else {
            return XCTFail("no summary")
        }
        XCTAssertTrue(summary.hasPrefix(
            "Sammendraget hvelvet har laget, vist på norsk: Petter Nielsen (identitet …\(GroupLabels.identitySuffix(of: try descriptor(petter)))) får rollen «Eier» fra i dag. Policy v1 blir v2."
        ), summary)
        XCTAssertEqual(texts(state[GroupState.journal], "what").last, "Forslag: Legg til Petter Nielsen som eier (policy v2)")

        // Approved the next day: that is when policy v2 and Petter start.
        clock.now = clock.now.addingTimeInterval(20 * 60 * 60)
        let approvedAt = clock.now
        // Read the next day, the card still says Petter gets the role from
        // today, not from the day it was proposed: nobody gets a role
        // before it is signed, and «eier siden» will say the day it is.
        state = try await groupState(group, as: kjetil)
        guard case .string(let nextDay)? = rows(state[GroupState.proposals]).first?["summary"] else {
            return XCTFail("no summary the next day")
        }
        XCTAssertTrue(nextDay.contains("får rollen «Eier» fra i dag."), nextDay)
        XCTAssertFalse(nextDay.contains(day(proposedAt, "dd.MM.yyyy")), nextDay)
        let signed = try await decide(addPetter, in: group, as: kjetil)
        XCTAssertEqual(signed[Proposal.status], .string("signed"))
        let admitted = await admit(petter, to: group)
        XCTAssertEqual(admitted, .signed)
        clock.now = clock.now.addingTimeInterval(30 * 60)
        _ = try await issue(sara, TestRole.student, by: kjetil, in: group)
        clock.now = clock.now.addingTimeInterval(30 * 60)
        _ = try await issue(ola, TestRole.student, by: petter, in: group)
        clock.now = clock.now.addingTimeInterval(10 * 60)
        let doomed = try await issue(nameless, TestRole.student, by: petter, in: group)
        clock.now = clock.now.addingTimeInterval(15 * 60)
        let revokedAt = clock.now
        let revoke = try created(
            from: try await group.set(
                keypath: GroupEntityContract.roleRevoke, value: .object([GroupEntityCell.DraftField.id: .string(doomed)]),
                requester: petter),
            "role.revoke")
        let revoked = try await decide(revoke, in: group, as: petter)
        XCTAssertEqual(revoked[Proposal.status], .string("signed"))

        state = try await groupState(group, as: kjetil)
        XCTAssertNotEqual(day(proposedAt, "dd.MM"), day(approvedAt, "dd.MM"))
        XCTAssertEqual(state[GroupState.policyLabel], .string("Policy v2 · siden \(day(approvedAt, "dd.MM.yyyy"))"))
        XCTAssertEqual(texts(state[GroupState.owners], "since"), [
            "eier siden \(day(GroupDefinition.date(stage.definition.sealedAt)!, "dd.MM"))",
            "eier siden \(day(approvedAt, "dd.MM"))",
        ])
        let nameless4 = "identitet …\(try IdentityLinkProtocolService.identity(from: try descriptor(nameless)).did().suffix(4))"
        XCTAssertEqual(texts(state[GroupState.roles], "holder"), ["Sara Nilsen", "Sara Nilsen", "Ola Student", nameless4])
        XCTAssertEqual(texts(state[GroupState.roles], "status"), ["aktiv", "aktiv", "aktiv", "trukket \(day(revokedAt, "dd.MM"))"])
        XCTAssertEqual(texts(state[GroupState.roles], "detail"), [
            "Forsker · MasterHAVEN26 · gyldig til 30.06.2027 · gitt av Kjetil",
            "Student · MasterHAVEN26 · gyldig til 30.06.2027 · gitt av Kjetil",
            "Student · MasterHAVEN26 · gyldig til 30.06.2027 · gitt av Petter Nielsen",
            "Student · MasterHAVEN26 · trukket av Petter Nielsen",
        ])
        XCTAssertEqual(state[GroupState.rolesCount], .string("3 aktive, 1 trukket"))
        XCTAssertEqual(texts(state[GroupState.journal], "what"), [
            "Gruppa opprettet med policy v1 (Kjetil eneste eier)",
            "Rollen «Forsker» gitt til Sara Nilsen, godkjent av Kjetil",
            "Policy v2: Petter Nielsen får rollen «Eier». Endrer hvem som bestemmer: Endre policy eller eiere. Godkjent av Kjetil.",
            "Rollen «Student» gitt til Sara Nilsen, godkjent av Kjetil",
            "Rollen «Student» gitt til Ola Student, godkjent av Petter Nielsen",
            "Rollen «Student» gitt til \(nameless4), godkjent av Petter Nielsen",
            "Rollen «Student» trukket for \(nameless4), godkjent av Petter Nielsen",
        ])
        let everything = try canonicalJSON(ValueType.object(state))
        XCTAssertFalse(everything.contains("rolle(r)"))
        XCTAssertFalse(texts(state[GroupState.roles], "holder").contains { $0.contains("did:") })

        // Mine roller: what each holder reads of their own roles.
        func mine(_ holder: Identity) async throws -> Object {
            let answer = try await group.get(keypath: GroupEntityContract.credentialsMine, requester: holder)
            guard case .object(let object) = answer, case .object(let state)? = object["state"] else {
                throw GroupEntityTestFailure(what: "credentials.mine has no state: \(answer)")
            }
            return state
        }
        let saraSees = try await mine(sara)
        XCTAssertEqual(saraSees["hasRevoked"], .bool(false))
        XCTAssertEqual(saraSees["revokedNote"], .string(""))
        XCTAssertEqual(saraSees["revokedNotes"], .list([]))
        XCTAssertEqual(texts(saraSees["roles"], "title"), ["Forsker", "Student"])
        XCTAssertEqual(texts(saraSees["roles"], "status"), ["gyldig", "gyldig"])
        XCTAssertEqual(texts(saraSees["roles"], "issuer"), Array(repeating: "Utstedt av Informasjonssystemer, godkjent av Kjetil", count: 2))
        XCTAssertEqual(texts(saraSees["roles"], "validity"), Array(repeating: "Kull MasterHAVEN26 · gyldig til 30.06.2027", count: 2))
        let revokedSees = try await mine(nameless)
        XCTAssertEqual(revokedSees["hasRevoked"], .bool(true))
        XCTAssertEqual(revokedSees["revokedNote"], .string(
            "Informasjonssystemer trakk rollen «Student» \(day(revokedAt, "dd.MM.yyyy")). Celler som krevde den, slipper deg ikke inn lenger. Spør en av eierne hvis dette er feil."))
        // The same note as the one row «Mine roller» lists.
        XCTAssertEqual(revokedSees["revokedNotes"], .list([.object(["note": try XCTUnwrap(revokedSees["revokedNote"])])]))
        XCTAssertEqual(texts(revokedSees["roles"], "status"), ["trukket \(day(revokedAt, "dd.MM"))"])
        XCTAssertEqual(texts(revokedSees["roles"], "issuer"), ["Utstedt av Informasjonssystemer, trukket av Petter Nielsen"])
        XCTAssertEqual(texts(revokedSees["roles"], "validity"), ["Kull MasterHAVEN26 · var gyldig til 30.06.2027"])
        // Nobody else's role is in a holder's state.
        XCTAssertFalse(try canonicalJSON(ValueType.object(saraSees)).contains("Ola"))
    }

    // MARK: One identity, one suffix; names only from what was decided (#g3-rettinger review)

    /// The suffix after «identitet …» in `text`.
    private func suffixes(in text: String) -> [String] {
        var found: [String] = []
        var rest = Substring(text)
        while let range = rest.range(of: "identitet …") {
            found.append(String(rest[range.upperBound...].prefix(4)))
            rest = rest[range.upperBound...]
        }
        return found
    }

    func testTheRecipientLineAndThePendingSummaryShowTheSameIdentitySuffix() async throws {
        let ola = await identity("student:ola", displayName: "Ola Student")
        recipientResolver = StubRecipientResolver(table: ["K7QX-2M": try descriptor(ola)], accepted: ["K7QX-2M": true])
        let stage = try await makeGroupStage(founderNames: ["kjetil", "petter"])
        let (group, kjetil, petter) = (stage.group, stage.founders[0], stage.founders[1])
        let draft = try await setDraft(GroupEntityContract.newRoleRecipientSet, .string("K7QX-2M"), in: group, as: kjetil)
        _ = try await setDraft(GroupEntityContract.newRoleRoleSet, .string(TestRole.student), in: group, as: kjetil)
        _ = try await setDraft(GroupEntityContract.newRoleValidUntilSet, .string("30.06.2027"), in: group, as: kjetil)
        guard case .string(let line)? = draft[DraftField.recipientResolved] else {
            return XCTFail("no recipient line: \(draft)")
        }
        let onTheForm = suffixes(in: line)
        XCTAssertEqual(onTheForm.count, 1, line)
        let submitted = try created(
            try await group.set(keypath: GroupEntityContract.newRoleSubmit, value: .object([:]), requester: kjetil))
        // What the other owner reads on the card, and in the challenge they
        // answer, names Ola by the suffix the form showed.
        let state = try await groupState(group, as: petter)
        let row = try XCTUnwrap(rows(state[GroupState.proposals]).first { $0["id"] == .string(submitted.proposalID) })
        guard case .string(let card)? = row["summary"] else { return XCTFail("no summary") }
        XCTAssertTrue(card.contains("Ola Student (identitet …\(onTheForm[0]))"), card)
        XCTAssertEqual(suffixes(in: card), onTheForm, card)
        // It is the suffix of the key the vault signs the role for: the
        // last four characters of the holder's did:key, not of the uuid.
        let did = try IdentityLinkProtocolService.identity(from: try descriptor(ola)).did()
        XCTAssertEqual(OrganizationSummary.decode(submitted.proposal.payloadSummary)?.text("holder"), did)
        XCTAssertEqual(onTheForm, [String(did.suffix(4))])
        XCTAssertNotEqual(onTheForm, [String(ola.uuid.suffix(4))])
        // Once it is signed, the role row, the owner rows and the journal
        // use the same key: no line shows another suffix for Ola.
        _ = try await decide(submitted, in: group, as: kjetil)
        let after = try await groupState(group, as: kjetil)
        XCTAssertEqual(texts(after[GroupState.roles], "holder"), ["Ola Student"])
        for text in texts(after[GroupState.journal], "what") + texts(after[GroupState.roles], "holder") {
            XCTAssertFalse(text.contains("did:"), text)
        }
    }

    func testANameFromAProposalTheOwnersTurnedDownNamesNobody() async throws {
        let stage = try await makeGroupStage(founderNames: ["kjetil", "petter"])
        let (group, kjetil, petter) = (stage.group, stage.founders[0], stage.founders[1])
        let holder = await identity("member:x", displayName: "Xenia")
        // Kjetil types a name of his own choosing for X's key.
        var typed = try descriptor(holder)
        typed.displayName = "Kjetil Hansen"
        var payload = try roleRequest(subject: holder, role: TestRole.researcher, cohort: "MasterHAVEN26")
        payload[Proposal.subject] = descriptorObject(typed)
        let wrong = try await createProposal(payload, in: group, as: kjetil)
        // The card names X as proposed, so the approver sees what is asked.
        var state = try await groupState(group, as: petter)
        guard case .string(let card)? = rows(state[GroupState.proposals]).first?["summary"] else {
            return XCTFail("no summary")
        }
        XCTAssertTrue(card.contains("Kjetil Hansen (identitet …\(GroupLabels.identitySuffix(of: typed)))"), card)
        let rejected = try await decide(wrong, in: group, as: petter, .reject)
        XCTAssertEqual(rejected[Proposal.status], .string("rejected"))
        // The rejected line says which role for whom it was, as proposed.
        state = try await groupState(group, as: kjetil)
        let rejectedLine = try XCTUnwrap(texts(state[GroupState.journal], "what").first { $0.hasPrefix("Avvist av ") })
        XCTAssertTrue(rejectedLine.contains("«Forsker»"), rejectedLine)
        XCTAssertNotEqual(rejectedLine, "Avvist av petter: Gi rolle")

        // Later X gets a role through a descriptor without a name: X is
        // shown by the suffix of their key, never by the name the others
        // turned down.
        var nameless = try descriptor(holder)
        nameless.displayName = nil
        payload[Proposal.subject] = descriptorObject(nameless)
        payload[Proposal.role] = .string(TestRole.student)
        let right = try await createProposal(payload, in: group, as: kjetil)
        state = try await groupState(group, as: petter)
        guard case .string(let second)? = rows(state[GroupState.proposals]).first?["summary"] else {
            return XCTFail("no summary")
        }
        XCTAssertFalse(second.contains("Kjetil Hansen"), second)
        _ = try await decide(right, in: group, as: kjetil)
        state = try await groupState(group, as: kjetil)
        let shortX = "identitet …\(GroupLabels.identitySuffix(of: nameless))"
        XCTAssertEqual(texts(state[GroupState.roles], "holder"), [shortX])
        let journal = texts(state[GroupState.journal], "what")
        XCTAssertTrue(journal.contains { $0.hasPrefix("Rollen «Student» gitt til \(shortX)") }, "\(journal)")
        XCTAssertEqual(journal.filter { $0.contains("Kjetil Hansen") }, [rejectedLine], "\(journal)")
    }

    func testARecipientWithoutANameIsShownByTheirSuffixNotTheHostsLabel() async throws {
        let nameless = await identity("student:nameless", displayName: " ")
        var found = try descriptor(nameless)
        found.displayName = nil
        // A host that labels a recipient without a name with words of its own.
        struct LabellingResolver: GroupRecipientResolving {
            var descriptor: IdentityPublicKeyDescriptor
            func resolve(reference: String, requester: Identity) async -> (descriptor: IdentityPublicKeyDescriptor, label: String)? {
                reference == "N0NA-ME" ? (descriptor, "Uten navn") : nil
            }
            func invitationAccepted(reference: String, requester: Identity) async -> Bool? { nil }
        }
        recipientResolver = LabellingResolver(descriptor: found)
        let stage = try await makeGroupStage(founderNames: ["kjetil"])
        let (group, kjetil) = (stage.group, stage.founder)
        let suffix = GroupLabels.identitySuffix(of: found)
        var draft = try await setDraft(GroupEntityContract.newRoleRecipientSet, .string("N0NA-ME"), in: group, as: kjetil)
        XCTAssertEqual(draft[DraftField.recipientResolved], .string("identitet …\(suffix)"))
        _ = try await setDraft(GroupEntityContract.newRoleRoleSet, .string(TestRole.student), in: group, as: kjetil)
        draft = try await setDraft(GroupEntityContract.newRoleValidUntilSet, .string("30.06.2027"), in: group, as: kjetil)
        guard case .string(let preview)? = draft[DraftField.preview] else { return XCTFail("no preview") }
        XCTAssertTrue(preview.hasPrefix("Informasjonssystemer bekrefter at identitet …\(suffix) har rollen «Student»"), preview)
        XCTAssertFalse(try canonicalJSON(ValueType.object(draft)).contains("Uten navn"))
    }
}
