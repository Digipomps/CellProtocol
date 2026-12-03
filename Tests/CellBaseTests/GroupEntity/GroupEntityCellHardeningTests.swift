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

// PDD informasjonssystemer-gruppeentitet, WP11. What the review of steps 7 to
// 11 found: a vault whose store failed is recovered through the group cell,
// the group's own identities are never owners, admission holds inside the
// gate, and the owners hear the flow.

/// Holds whoever enters until it is released.
private final class Hold: @unchecked Sendable {
    private let lock = NSLock()
    private var isEntered = false
    private var isReleased = false

    private func read(_ keyPath: KeyPath<Hold, Bool>) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return self[keyPath: keyPath]
    }

    var entered: Bool { read(\.isEntered) }

    func release() {
        lock.lock()
        isReleased = true
        lock.unlock()
    }

    private func enter() {
        lock.lock()
        isEntered = true
        lock.unlock()
    }

    func enterAndWait() async {
        enter()
        while read(\.isReleased) == false {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }
}

/// Notes that a flow ended.
private final class Ending: @unchecked Sendable {
    private let lock = NSLock()
    private var failure: Error?
    private var isOver = false

    func end(_ completion: Subscribers.Completion<Error>) {
        lock.lock()
        isOver = true
        if case .failure(let error) = completion {
            failure = error
        }
        lock.unlock()
    }

    var over: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isOver
    }

    var error: Error? {
        lock.lock()
        defer { lock.unlock() }
        return failure
    }
}

extension GroupEntityCellTests {
    private func kinds(_ group: GroupEntityCell) -> [String] {
        group.currentLog.events.map(\.kind)
    }

    private func held(_ group: GroupEntityCell, _ created: CreatedProposal) throws -> GroupProposalRecord {
        try XCTUnwrap(group.currentLog.records.first { $0.proposal.proposalID == created.proposalID })
    }

    private func proposalID(of element: FlowElement) -> String? {
        guard case .object(let content) = element.content,
              case .string(let id)? = content[Proposal.proposalID] else {
            return nil
        }
        return id
    }

    // MARK: A vault whose store failed

    func testVaultStoreFailureDuringAnApprovalIsRecoveredThroughTheGroupCell() async throws {
        let stage = try await makeGroupStage()
        let storage = try XCTUnwrap(front)
        var vaultPhase: OrganizationVaultCell.Phase
        let (group, founder) = (stage.group, stage.founder)
        let ada = await identity("student:ada", displayName: "Ada")
        let grace = await identity("student:grace", displayName: "Grace")
        let created = try await createProposal(try roleRequest(subject: ada), in: group, as: founder)

        // The vault's disk drops the write. The approval is in the group's
        // log, and nothing was signed.
        storage.failWrites(for: stage.vault.uuid, true)
        await assertGroupError(.persistenceUnavailable, "an approval the vault could not store") {
            try await self.decide(created, in: group, as: founder)
        }
        vaultPhase = await stage.vault.currentPhase()
        XCTAssertEqual(vaultPhase, .storeFailed)
        XCTAssertEqual(try held(group, created).status, .pending)
        XCTAssertEqual(try held(group, created).approvals.count, 1)

        // Storage answers again. The group cell brings the vault back by
        // itself: no restart, and no stop by the operator.
        storage.failWrites(for: stage.vault.uuid, false)
        let state = try await groupState(group, as: founder)
        XCTAssertEqual(state[GroupState.phase], .string("ready"), "the group stayed in storeFailed")
        vaultPhase = await stage.vault.currentPhase()
        XCTAssertEqual(vaultPhase, .ready)

        // The next mutation signs what waited with enough approvals.
        _ = try await createProposal(try roleRequest(subject: grace, role: TestRole.supervisor), in: group, as: founder)
        let signed = try held(group, created)
        XCTAssertEqual(signed.status, .signed)
        XCTAssertNotNil(signed.resultRef)
        let journal = try await vaultJournalCount(stage)
        XCTAssertEqual(journal, .integer(2))
        XCTAssertTrue(kinds(group).contains("signed"))
    }

    func testSignatureThatReachedStorageBeforeTheStoreFailedIsNotSweptAsExpired() async throws {
        let stage = try await makeGroupStage()
        let storage = try XCTUnwrap(front)
        var vaultPhase: OrganizationVaultCell.Phase
        let (group, founder) = (stage.group, stage.founder)
        let ada = await identity("student:ada", displayName: "Ada")
        let issue = try await createProposal(try roleRequest(subject: ada), in: group, as: founder)
        let issued = try await decide(issue, in: group, as: founder)
        guard case .string(let credentialID)? = issued[Proposal.resultRef] else {
            return XCTFail("no credential id: \(issued)")
        }
        let revoke = try await createProposal(revokeRequest([credentialID]), in: group, as: founder)

        // The write lands and cannot be read back. The vault cell cannot
        // tell that from a write that was lost.
        storage.failLoads(for: stage.vault.uuid, true)
        await assertGroupError(.persistenceUnavailable, "an approval whose store could not be read back") {
            try await self.decide(revoke, in: group, as: founder)
        }
        vaultPhase = await stage.vault.currentPhase()
        XCTAssertEqual(vaultPhase, .storeFailed)
        XCTAssertEqual(try held(group, revoke).status, .pending)

        // While the file cannot be read the group says so and nothing more.
        var state = try await groupState(group, as: founder)
        XCTAssertEqual(state[GroupState.phase], .string("storeFailed"))
        XCTAssertEqual(Set(state.keys), Self.groupRefusedFields)
        vaultPhase = await stage.vault.currentPhase()
        XCTAssertEqual(vaultPhase, .storeFailed)

        // The file can be read again. It holds the revocation, so the
        // record is signed. It is not swept as a revocation the status list
        // has moved past.
        storage.failLoads(for: stage.vault.uuid, false)
        state = try await groupState(group, as: founder)
        XCTAssertEqual(state[GroupState.phase], .string("ready"))
        let record = try held(group, revoke)
        XCTAssertEqual(record.status, .signed)
        XCTAssertEqual(record.statusReason, "reconciled")
        XCTAssertFalse(kinds(group).contains("expired"))
        let ledger = try await vaultLedger(stage.vault, as: stage.cellOwner)
        XCTAssertEqual(ledger[OrganizationVaultCell.LedgerField.revokedCredentialIDs], .list([.string(credentialID)]))
        XCTAssertEqual(rows(ledger[OrganizationVaultCell.LedgerField.journal]).count, 3)
    }

    func testAViewReadOutsideTheGateBeforeASignDoesNotRefuseTheGroup() async throws {
        let stage = try await makeGroupStage()
        let (group, founder) = (stage.group, stage.founder)
        let ada = await identity("student:ada", displayName: "Ada")

        // A caller of an open key reads the vault outside the gate. Its
        // ledger does not hold what is signed next.
        let stale = await group.vaultView(await group.binding())
        XCTAssertEqual(stale.ledger?.journal.count, 1)

        // An owner's mutation signs a role meanwhile.
        let created = try await createProposal(try roleRequest(subject: ada), in: group, as: founder)
        let decided = try await decide(created, in: group, as: founder)
        XCTAssertEqual(decided[Proposal.status], .string("signed"))

        // The caller saw the vault's store failed and asked it for its
        // ledger, which brings the log to be held against the journal again.
        group.write { $0.started = false }
        let view = await group.started(after: stale)
        XCTAssertEqual(view.ledger?.journal.count, 2, "the log was held against the ledger read outside the gate")

        // The log is held against the journal as it is now: nothing is behind.
        let state = try await groupState(group, as: founder)
        XCTAssertEqual(state[GroupState.phase], .string("ready"))
        XCTAssertNil(group.read { $0.localRefusal })
    }

    // MARK: The group's own identities are not owners

    func testGroupIdentitiesCannotBeMadeOwners() async throws {
        let stage = try await makeGroupStage()
        let (group, founder) = (stage.group, stage.founder)
        let code = GroupEntityCellError.refused("owner_is_group_identity")

        for (name, own) in [("cell owner", stage.definition.cellOwnerKey), ("custodian", stage.definition.custodianKey)] {
            await assertGroupError(code, "an amendment that adds the \(name) identity") {
                try await self.createProposal(self.amendRequest(addOwner: own), in: group, as: founder)
            }
            await assertGroupError(code, "owner.propose for the \(name) identity") {
                try await group.set(
                    keypath: GroupEntityContract.ownerPropose,
                    value: .object([Proposal.subject: self.descriptorObject(own)]),
                    requester: founder
                )
            }
            // The same key under another uuid, and the same uuid with
            // another key.
            var sameKey = own
            sameKey.uuid = UUID().uuidString
            await assertGroupError(code, "the \(name) key under another uuid") {
                try await self.createProposal(self.amendRequest(addOwner: sameKey), in: group, as: founder)
            }
            var sameUUID = try descriptor(try await identity("founder:\(UUID().uuidString)"))
            sameUUID.uuid = own.uuid
            await assertGroupError(code, "the \(name) uuid with another key") {
                try await self.createProposal(self.amendRequest(addOwner: sameUUID), in: group, as: founder)
            }
        }
        XCTAssertEqual(group.currentLog.records, [])
        XCTAssertEqual(kinds(group), ["genesis"])
    }

    func testCellOwnerNamedInThePolicyStillOpensNothingByOwnerProof() async throws {
        let stage = try await makeGroupStage()
        let (group, vault, founder, cellOwner) = (stage.group, stage.vault, stage.founder, stage.cellOwner)

        // The group cell does not build this policy. It is put in force
        // behind it, by calling the vault cell as the cell owner with the
        // founder's approval.
        let current = try stage.definition.initialPolicy()
        let next = try GovernancePolicy.ownerGroup(
            policyID: current.policyID,
            version: current.version + 1,
            previousPolicyHash: try current.policyHash(),
            owners: current.owners + [stage.definition.cellOwnerKey],
            agreement: .rolesOneGovernanceAll,
            ownerRoleID: current.ownerRoleID,
            validFrom: "2026-12-02T12:00:00Z"
        )
        let amendment = try await propose(try amendmentPayload(next: next, proposer: founder), in: vault, as: cellOwner)
        let bundle = try await bundleJSON(amendment.proposal, approvedBy: [founder])
        _ = try await sign(bundleJSON: bundle, payloadJSON: amendment.payloadJSON, in: vault, as: cellOwner)

        // The policy in force names the cell owner, so the probe says yes.
        let probe = try await group.get(keypath: GroupEntityContract.admission, requester: cellOwner)
        XCTAssertEqual(probe, .bool(true))
        // Its proof of owning the cell opens nothing all the same: every
        // key needs a signed contract.
        for key in GroupEntityCell.implementedReadKeys {
            await assertDenied("\(key) read by the cell owner on owner proof") {
                try await group.get(keypath: key, requester: cellOwner)
            }
        }
        let student = await identity("student:ada", displayName: "Ada")
        await assertDenied("proposal.create by the cell owner on owner proof") {
            try await group.set(
                keypath: GroupEntityContract.proposalCreate,
                value: .object(try self.roleRequest(subject: student)),
                requester: cellOwner
            )
        }
        do {
            _ = try await group.flow(requester: cellOwner)
            XCTFail("the flow was opened on owner proof")
        } catch {
            XCTAssertEqual(error as? StreamState, .denied)
        }
        XCTAssertEqual(group.currentLog.records, [])
    }

    // MARK: Admission inside the gate

    func testOwnerRemovedWhileTheCallWaitedIsRefusedInsideTheGate() async throws {
        let stage = try await makeGroupStage(founderNames: ["kjetil", "petter"])
        let group = stage.group
        let (kjetil, petter) = (stage.founders[0], stage.founders[1])
        let verifier = try XCTUnwrap(stage.verifier)
        let student = await identity("student:ada", displayName: "Ada")
        let rolePayload = ValueType.object(try roleRequest(subject: student))

        let removal = try await createProposal(amendRequest(removeOwnerUUID: petter.uuid), in: group, as: kjetil)
        let first = try await decide(removal, in: group, as: petter)
        XCTAssertEqual(first[Proposal.status], .string("pending"))

        // Kjetil's approval, the one that signs the amendment, is held
        // inside the gate at the passkey check.
        let hold = Hold()
        verifier.beforeAnswer = { await hold.enterAndWait() }
        let approving = Task { try await self.decide(removal, in: group, as: kjetil) }
        try await withTimeout(seconds: 20, "the approval never reached the passkey check") {
            while hold.entered == false {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
        }

        // Petter is still an owner when these two calls come in. They pass
        // the check at the door and wait at the gate.
        let creating = Task {
            try await group.set(keypath: GroupEntityContract.proposalCreate, value: rolePayload, requester: petter)
        }
        let reading = Task {
            try await group.get(keypath: GroupEntityContract.state, requester: petter)
        }
        try await Task.sleep(nanoseconds: 1_000_000_000)
        verifier.beforeAnswer = nil
        hold.release()

        let signed = try await approving.value
        XCTAssertEqual(signed[Proposal.status], .string("signed"))
        await assertDenied("proposal.create by an owner removed while the call waited") {
            try await creating.value
        }
        await assertDenied("state read by an owner removed while the call waited") {
            try await reading.value
        }
        XCTAssertEqual(group.currentLog.records.count, 1, "a record proposed by a non-owner was kept")
        XCTAssertEqual(group.currentLog.records.filter { $0.status == .pending }.count, 0)
    }

    // MARK: The flow

    func testOwnersHearTheFlowAndARemovedOwnerHearsNoMore() async throws {
        let stage = try await makeGroupStage(founderNames: ["kjetil", "petter"])
        let group = stage.group
        let (kjetil, petter) = (stage.founders[0], stage.founders[1])
        let stranger = try await identity("stranger")
        let student = await identity("student:ada", displayName: "Ada")

        for (name, requester) in [("the cell owner", stage.cellOwner), ("a stranger", stranger), ("the scaffold owner", stage.nodeOwner)] {
            do {
                _ = try await group.flow(requester: requester)
                XCTFail("the flow was opened for \(name)")
            } catch {
                XCTAssertEqual(error as? StreamState, .denied, name)
            }
        }

        let (heardByKjetil, heardByPetter) = (GroupTestFlowCollector(), GroupTestFlowCollector())
        let petterEnding = Ending()
        heardByKjetil.cancellable = try await group.flow(requester: kjetil)
            .sink(receiveCompletion: { _ in }, receiveValue: { heardByKjetil.append($0) })
        heardByPetter.cancellable = try await group.flow(requester: petter)
            .sink(receiveCompletion: { petterEnding.end($0) }, receiveValue: { heardByPetter.append($0) })

        // An owner hears that another owner proposed.
        let removal = try await createProposal(amendRequest(removeOwnerUUID: petter.uuid), in: group, as: kjetil)
        let heard = try await awaitEvent(GroupEntityCell.proposalCreatedTopic, in: heardByPetter)
        XCTAssertEqual(proposalID(of: heard), removal.proposalID)
        XCTAssertEqual(heard.origin, group.uuid)

        // The amendment that removes petter is signed.
        _ = try await decide(removal, in: group, as: petter)
        let signed = try await decide(removal, in: group, as: kjetil)
        XCTAssertEqual(signed[Proposal.status], .string("signed"))

        // What happens afterwards reaches kjetil. Petter still holds the
        // contract, and the flow is closed to him.
        let later = try await createProposal(try roleRequest(subject: student), in: group, as: kjetil)
        try await withTimeout(seconds: 20, "the later proposal never reached the owner who is left") {
            while heardByKjetil.elements.contains(where: { self.proposalID(of: $0) == later.proposalID }) == false {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
        }
        try await withTimeout(seconds: 20, "the removed owner's flow was not closed") {
            while petterEnding.over == false {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
        }
        XCTAssertEqual(petterEnding.error as? StreamState, .denied)
        XCTAssertFalse(
            heardByPetter.elements.contains { proposalID(of: $0) == later.proposalID },
            "a removed owner heard of a later proposal"
        )
        do {
            _ = try await group.flow(requester: petter)
            XCTFail("the flow was opened again for the removed owner")
        } catch {
            XCTAssertEqual(error as? StreamState, .denied)
        }
    }
}
