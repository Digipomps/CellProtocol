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
@_spi(Testing) @testable import CellBase

// The node owner can stop and resume the group's vault and can do nothing
// else there. Both go through an Agreement the vault cell signs only for the
// node owner's key as the host of its resolver holds it. A stop holds in every
// phase and survives a restart; the node ledger is written first.

final class OrganizationVaultCellOperatorTests: GroupVaultCellTestCase {
    private struct Stage {
        var parties: Parties
        var definition: GroupDefinition
        var cell: OrganizationVaultCell
        var owner: Identity
        var founder: Identity
        var operatorIdentity: Identity
    }

    /// A node with its own owner, and on it a group that exists.
    private func makeStage(createGroup create: Bool = true, withLedger: Bool = true) async throws -> Stage {
        let parties = try await makeParties()
        let definition = try makeDefinition(parties)
        let cell = try await startFresh(definition, withLedger: withLedger)
        if create {
            try await createGroup(in: cell, definition: definition, parties: parties)
        }
        return Stage(
            parties: parties,
            definition: definition,
            cell: cell,
            owner: parties.cellOwner,
            founder: try XCTUnwrap(parties.founders.first),
            operatorIdentity: try XCTUnwrap(nodeOwner)
        )
    }

    private static let stopReason = "Stoppet av drift etter varsel fra eierne."

    private func ledgerHead() -> GroupLedgerHead? {
        shelf.ledger?.head
    }

    // MARK: The contract

    func testOperatorContractCarriesOnlyTheThreeOperateGrants() async throws {
        let stage = try await makeStage()
        let (cell, operatorIdentity) = (stage.cell, stage.operatorIdentity)
        let stranger = try await identity("stranger")

        // The template is the three operate grants and nothing else.
        XCTAssertEqual(
            Set(cell.agreementTemplate.grants.map { "\($0.keypath) \($0.permission.permissionString)" }),
            Set(Self.operateGrants.map { "\($0.keypath) \($0.permission)" }))
        XCTAssertEqual(cell.agreementTemplate.grants.count, 3)

        // The probe the template's condition reads. It answers the node
        // owner and nobody else.
        let probe = OrganizationVaultCellContract.operatorAdmission
        let operatorProbe = try await cell.get(keypath: probe, requester: operatorIdentity)
        XCTAssertEqual(operatorProbe, .bool(true))
        let strangerProbe = try await cell.get(keypath: probe, requester: stranger)
        XCTAssertEqual(strangerProbe, .bool(false))
        let founderProbe = try await cell.get(keypath: probe, requester: stage.founder)
        XCTAssertEqual(founderProbe, .bool(false))
        let ownerProbe = try await cell.get(keypath: probe, requester: stage.owner)
        XCTAssertEqual(ownerProbe, .bool(false), "the group's cell identity is not the operator")

        // The node owner's public descriptor without the key behind it.
        let impostor = IdentityLinkProtocolService.identity(from: try descriptor(operatorIdentity))
        let impostorProbe = try? await cell.get(keypath: probe, requester: impostor)
        XCTAssertNotEqual(impostorProbe, .bool(true))
        let impostorContract = await cell.addAgreement(operatorRequest(for: cell, grants: Self.operateGrants), for: impostor)
        XCTAssertEqual(impostorContract, .rejected)

        // Nobody else gets the contract, whatever they ask for.
        for (name, requester) in [("stranger", stranger), ("founder", stage.founder)] {
            let state = await cell.addAgreement(operatorRequest(for: cell, grants: Self.operateGrants), for: requester)
            XCTAssertEqual(state, .rejected, "\(name) was given the operator contract")
            await assertDenied("operate.state read by \(name)") {
                try await cell.get(keypath: OrganizationVaultCellContract.operateState, requester: requester)
            }
            await assertDenied("operate.stop by \(name)") {
                try await cell.set(
                    keypath: OrganizationVaultCellContract.operateStop,
                    value: self.stopPayload(Self.stopReason),
                    requester: requester
                )
            }
            await assertDenied("operate.resume by \(name)") {
                try await cell.set(
                    keypath: OrganizationVaultCellContract.operateResume, value: .object([:]), requester: requester)
            }
        }

        // The node owner is refused any grant beyond the three, alone or
        // together with them.
        let ownerKeys: [(keypath: String, permission: String)] = [
            (OrganizationVaultCellContract.sign, "-w--"),
            (OrganizationVaultCellContract.sign, "-w-s"),
            (OrganizationVaultCellContract.propose, "-w--"),
            (OrganizationVaultCellContract.genesis, "-w--"),
            (OrganizationVaultCellContract.ledger, "r---"),
            (OrganizationVaultCellContract.state, "r---"),
            ("feed", "r---"),
            (OrganizationVaultCellContract.operateStop, "rw--"),
            (OrganizationVaultCellContract.operateResume, "rw--"),
        ]
        for extra in ownerKeys {
            let alone = await cell.addAgreement(operatorRequest(for: cell, grants: [extra]), for: operatorIdentity)
            XCTAssertEqual(alone, .rejected, "a contract with \(extra.permission) on \(extra.keypath) was signed")
            let together = await cell.addAgreement(
                operatorRequest(for: cell, grants: Self.operateGrants + [extra]), for: operatorIdentity
            )
            XCTAssertEqual(together, .rejected, "a contract with the operate grants and \(extra.keypath) was signed")
        }
        // A request that drops the template's condition is refused too.
        let unconditional = operatorRequest(for: cell, grants: Self.operateGrants)
        unconditional.conditions = []
        let withoutCondition = await cell.addAgreement(unconditional, for: operatorIdentity)
        XCTAssertEqual(withoutCondition, .rejected)

        // Before it has the contract the node owner reads nothing.
        await assertDenied("operate.state before the contract") {
            try await cell.get(keypath: OrganizationVaultCellContract.operateState, requester: operatorIdentity)
        }

        // The three operate grants are signed.
        let signed = await cell.addAgreement(operatorRequest(for: cell, grants: Self.operateGrants), for: operatorIdentity)
        XCTAssertEqual(signed, .signed)

        // What the contract reads: five fields and the mark of a test host,
        // none of them about owners, roles or the journal.
        let state = try await operateState(cell, as: operatorIdentity)
        XCTAssertEqual(Set(state.keys), Self.operateStateFields)
        XCTAssertEqual(state[Operate.phase], .string("ready"))
        XCTAssertEqual(state[Operate.refusal], .null)
        XCTAssertEqual(state[Operate.stopped], .bool(false))
        XCTAssertEqual(state[Operate.stoppedAt], .null)
        XCTAssertEqual(state[Operate.recorded], .bool(false))
        XCTAssertEqual(state[Operate.testHost], .bool(true))

        // With the contract in hand the owner-only keys are still closed.
        let student = try await identity("student:ada")
        let roleValue = ValueType.object(try rolePayload(subject: student, proposer: stage.founder))
        let seal = try await sealJSON(stage.definition, signedBy: stage.parties.founders)
        for key in OrganizationVaultCellContract.ownerOnlyReads.sorted() {
            await assertDenied("\(key) read with the operator contract") {
                try await cell.get(keypath: key, requester: operatorIdentity)
            }
        }
        await assertDenied("propose with the operator contract") {
            try await cell.set(keypath: OrganizationVaultCellContract.propose, value: roleValue, requester: operatorIdentity)
        }
        await assertDenied("sign with the operator contract") {
            try await cell.set(
                keypath: OrganizationVaultCellContract.sign,
                value: self.signPayload(bundleJSON: Data(), payloadJSON: Data()),
                requester: operatorIdentity
            )
        }
        await assertDenied("genesis with the operator contract") {
            try await cell.set(keypath: OrganizationVaultCellContract.genesis, value: self.genesisPayload(seal), requester: operatorIdentity)
        }
        let journal = try await vaultState(cell, as: stage.owner)[Field.journalCount]
        XCTAssertEqual(journal, .integer(1))
    }

    /// A contract that carries less than the template carries only that.
    func testAContractWithoutTheResumeGrantCannotResume() async throws {
        let stage = try await makeStage()
        let (cell, operatorIdentity) = (stage.cell, stage.operatorIdentity)
        let two = Array(Self.operateGrants.prefix(2))
        let request = operatorRequest(for: cell, grants: two)
        request.signatories = [operatorIdentity]
        let signed = await cell.addAgreement(request, for: operatorIdentity)
        XCTAssertEqual(signed, .signed)
        _ = try await cell.set(
            keypath: OrganizationVaultCellContract.operateStop, value: stopPayload(Self.stopReason),
            requester: operatorIdentity)
        XCTAssertNotNil(cell.stopRecord)
        await assertDenied("operate.resume without the grant") {
            try await cell.set(
                keypath: OrganizationVaultCellContract.operateResume, value: .object([:]), requester: operatorIdentity)
        }
        XCTAssertNotNil(cell.stopRecord)
        XCTAssertNotNil(try ledgerStop())
    }

    /// The operator is the node owner of the host on the cell's own
    /// resolver. A cell on a resolver with no host has no operator, whoever
    /// asks and whatever the process holds elsewhere.
    func testNobodyIsTheOperatorWhereNoHostIsAttached() async throws {
        let parties = try await makeParties()
        let operatorIdentity = try XCTUnwrap(nodeOwner)
        // A host exists in this process, on another resolver.
        _ = try await startFresh(try makeDefinition(parties))

        let bare = makeResolver(on: InMemoryCellStorage())
        let cell = try await unregisteredVaultCell(owner: parties.cellOwner, on: bare)
        let probe = try await cell.get(keypath: OrganizationVaultCellContract.operatorAdmission, requester: operatorIdentity)
        XCTAssertEqual(probe, .bool(false))
        let contract = await cell.addAgreement(operatorRequest(for: cell, grants: Self.operateGrants), for: operatorIdentity)
        XCTAssertEqual(contract, .rejected)
        do {
            try await requestStop(on: cell, as: operatorIdentity, reason: Self.stopReason)
            XCTFail("a stop was accepted with no host attached")
        } catch let error as GroupTestOperatorError {
            XCTAssertEqual(error, .agreementRejected)
        }
        XCTAssertNil(cell.stopRecord)
        await assertPhase(cell, .refused(.notRegistered))
        let state = try await vaultState(cell, as: parties.cellOwner)
        XCTAssertNil(state[Field.testHost], "no host, so no host to be a test host")
    }

    // MARK: The stop

    func testNodeOwnerStopsThroughTheContractAndNothingIsProposedOrSignedAfterwards() async throws {
        let stage = try await makeStage()
        let (cell, owner, founder, operatorIdentity) = (stage.cell, stage.owner, stage.founder, stage.operatorIdentity)
        let student = try await identity("student:ada")
        let issuerDID = try IdentityLinkProtocolService.did(for: stage.definition.custodianKey)

        // One role exists, and one approved bundle is waiting to be signed.
        let credential = try await issueRole(to: student, approvedBy: [founder], in: cell, as: owner)
        let waiting = try await propose(try rolePayload(subject: founder, proposer: founder, role: TestRole.supervisor), in: cell, as: owner)
        let waitingBundle = try await bundleJSON(waiting.proposal, approvedBy: [founder])
        let snapshotBefore = try XCTUnwrap(cell.persistedSnapshotData)

        // A reason that says nothing is refused, and the vault is not stopped.
        await XCTAssertThrowsErrorAsync(
            try await self.requestStop(on: cell, as: operatorIdentity, reason: "stopp")
        ) { error in
            XCTAssertEqual(error as? OrganizationVaultCellError, .invalidPayload("reason_length"))
        }
        await assertVaultError(.invalidPayload("reason_missing"), "stop without a reason") {
            try await cell.set(keypath: OrganizationVaultCellContract.operateStop, value: .object([:]), requester: operatorIdentity)
        }
        await assertVaultError(.invalidPayload("reason_length"), "stop with a reason of 513 characters") {
            try await cell.set(
                keypath: OrganizationVaultCellContract.operateStop,
                value: self.stopPayload(String(repeating: "a", count: 513)),
                requester: operatorIdentity
            )
        }
        await assertVaultError(.invalidPayload("reason_length"), "stop with a reason that is not printable") {
            try await cell.set(
                keypath: OrganizationVaultCellContract.operateStop,
                value: self.stopPayload("Stoppet\u{0007} av drift."),
                requester: operatorIdentity
            )
        }
        XCTAssertNil(cell.stopRecord)
        XCTAssertNil(try ledgerStop())

        // The group's own cell identity owns the cell and still cannot stop
        // it: the stop is the operator contract's.
        await assertDenied("operate.stop by the cell owner") {
            try await cell.set(
                keypath: OrganizationVaultCellContract.operateStop,
                value: self.stopPayload(Self.stopReason),
                requester: owner
            )
        }
        XCTAssertNil(cell.stopRecord)

        // The stop, the way a host asks for it. The cell owner listens on
        // the vault cell's feed meanwhile.
        let events = GroupTestFlowCollector()
        let feed = try await cell.flow(requester: owner)
        events.cancellable = feed.sink(receiveCompletion: { _ in }, receiveValue: { events.append($0) })
        let answer = try await requestStop(on: cell, as: operatorIdentity, reason: Self.stopReason)
        XCTAssertEqual(answer[Operate.recorded], .bool(true))

        let record = try XCTUnwrap(cell.stopRecord)
        try await withTimeout(seconds: 20, "no vault.operate.stopped event reached the feed") {
            while events.elements.isEmpty {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
        }
        let event = try XCTUnwrap(events.elements.first)
        XCTAssertEqual(event.topic, OrganizationVaultCell.stoppedTopic)
        XCTAssertEqual(event.origin, cell.uuid)
        guard case .object(let content) = event.content else {
            return XCTFail("the event carries no object: \(event.content)")
        }
        XCTAssertEqual(content, [Operate.receiptID: .string(record.receiptID)], "ids only, not the reason")
        XCTAssertEqual(record.byUUID, operatorIdentity.uuid)
        XCTAssertEqual(record.reason, Self.stopReason)
        XCTAssertEqual(record.at, "2026-12-02T12:00:00Z")
        XCTAssertFalse(record.receiptID.isEmpty)
        // The node ledger holds the stop, signed by the node owner.
        let inLedger = try XCTUnwrap(try ledgerStop())
        XCTAssertEqual(inLedger.reason, Self.stopReason)
        XCTAssertEqual(host.entry(for: stage.definition.anchor)?.state.stop, inLedger)
        // Storage holds the stop beside the same snapshot bytes.
        let stored = try await storedVaultCell(uuid: cell.uuid)
        XCTAssertEqual(stored.stopRecord, record)
        XCTAssertEqual(stored.persistedSnapshotData, snapshotBefore)

        // Nothing more is proposed or signed. The refusal sits where the key
        // is used: these calls are the cell owner's own.
        let roleValue = ValueType.object(try rolePayload(subject: student, proposer: founder))
        await assertVaultError(.stopped, "propose after the stop") {
            try await cell.set(keypath: OrganizationVaultCellContract.propose, value: roleValue, requester: owner)
        }
        await assertVaultError(.stopped, "sign after the stop") {
            try await self.sign(bundleJSON: waitingBundle, payloadJSON: waiting.payloadJSON, in: cell, as: owner)
        }
        let seal = try await sealJSON(stage.definition, signedBy: stage.parties.founders)
        await assertVaultError(.stopped, "genesis after the stop") {
            try await cell.set(keypath: OrganizationVaultCellContract.genesis, value: self.genesisPayload(seal), requester: owner)
        }
        XCTAssertEqual(OrganizationVaultCellError.stopped.reasonCode, "stopped")

        // Reads still work, and say so.
        let state = try await vaultState(cell, as: owner)
        XCTAssertEqual(state[Field.phase], .string("ready"))
        XCTAssertEqual(state[Field.stopped], .bool(true))
        XCTAssertEqual(state[Field.journalCount], .integer(2), "nothing was signed after the stop")
        let ledger = try await vaultLedger(cell, as: owner)
        guard case .list(let credentials)? = ledger[OrganizationVaultCell.LedgerField.credentials] else {
            return XCTFail("no credentials in the ledger")
        }
        XCTAssertEqual(credentials.count, 1)
        let operatorView = try await operateState(cell, as: operatorIdentity)
        XCTAssertEqual(Set(operatorView.keys), Self.operateStateFields)
        XCTAssertEqual(operatorView[Operate.stopped], .bool(true))
        XCTAssertEqual(operatorView[Operate.stoppedAt], .string(record.at))
        XCTAssertEqual(operatorView[Operate.recorded], .bool(true))
        XCTAssertFalse(try canonicalJSON(ValueType.object(operatorView)).contains("drift"), "the reason is not shown")

        // A stop halts the group's actions. It does not revoke roles.
        let status = await CredentialStatusRegistry.shared.status(issuerDID: issuerDID, credentialID: credential.id)
        XCTAssertEqual(status, .valid)

        // Asked again later with another reason, the first stop stands:
        // neither the cell's file nor the node ledger is written again.
        clock.now = FixtureGroup.afterGenesis
        let writesBefore = storage.writeAttempts
        let headBefore = ledgerHead()
        try await requestStop(on: cell, as: operatorIdentity, reason: "En annen grunn, en uke senere.")
        XCTAssertEqual(storage.writeAttempts, writesBefore, "the repeated request, with its new contract, writes nothing")
        XCTAssertEqual(ledgerHead(), headBefore)
        XCTAssertEqual(cell.stopRecord, record)
        let storedAgain = try await storedVaultCell(uuid: cell.uuid)
        XCTAssertEqual(storedAgain.stopRecord, record)
        XCTAssertEqual(storedAgain.persistedSnapshotData, snapshotBefore)
        XCTAssertEqual(try ledgerStop(), inLedger)
        let again = try await cell.set(
            keypath: OrganizationVaultCellContract.operateStop,
            value: stopPayload(Self.stopReason),
            requester: operatorIdentity
        )
        guard case .object(let answered)? = again else {
            return XCTFail("operate.stop did not answer with the state")
        }
        XCTAssertEqual(answered[Operate.receiptID], .string(record.receiptID))
        XCTAssertEqual(answered[Operate.stopped], .bool(true))
        XCTAssertEqual(storage.writeAttempts, writesBefore)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(events.elements.count, 1, "a stop that changes nothing sends no event")
    }

    /// With no node ledger the cell's own record is the stop. If that
    /// cannot be stored either, the vault is not stopped and the caller is
    /// told so.
    func testStopThatCannotBeStoredAnywhereIsNotInEffect() async throws {
        let stage = try await makeStage(withLedger: false)
        let (cell, owner, operatorIdentity) = (stage.cell, stage.owner, stage.operatorIdentity)

        // Storage refuses the write.
        storage.failWrites = true
        await XCTAssertThrowsErrorAsync(
            try await self.requestStop(on: cell, as: operatorIdentity, reason: Self.stopReason)
        ) { error in
            XCTAssertEqual(error as? OrganizationVaultCellError, .persistenceUnavailable)
        }
        XCTAssertNil(cell.stopRecord)
        var stored = try await storedVaultCell(uuid: cell.uuid)
        XCTAssertNil(stored.stopRecord)
        var state = try await vaultState(cell, as: owner)
        XCTAssertEqual(state[Field.stopped], .bool(false))
        XCTAssertEqual(state[Field.phase], .string("ready"))
        storage.failWrites = false

        // Storage takes the write and loses it. The read-back tells, and
        // what storage holds decides from there.
        front.dropWrites = true
        await XCTAssertThrowsErrorAsync(
            try await self.requestStop(on: cell, as: operatorIdentity, reason: Self.stopReason)
        ) { error in
            XCTAssertEqual(error as? OrganizationVaultCellError, .persistenceUnavailable)
        }
        XCTAssertNil(cell.stopRecord)
        stored = try await storedVaultCell(uuid: cell.uuid)
        XCTAssertNil(stored.stopRecord)
        state = try await vaultState(cell, as: owner)
        XCTAssertEqual(state[Field.stopped], .bool(false))
        XCTAssertEqual(state[Field.phase], .string("storeFailed"))

        front.dropWrites = false
        let answer = try await requestStop(on: cell, as: operatorIdentity, reason: Self.stopReason)
        XCTAssertEqual(answer[Operate.recorded], .bool(false), "no ledger holds it")
        state = try await vaultState(cell, as: owner)
        XCTAssertEqual(state[Field.stopped], .bool(true))
        XCTAssertEqual(state[Field.phase], .string("ready"), "the vault was built again from what storage holds")
        stored = try await storedVaultCell(uuid: cell.uuid)
        XCTAssertNotNil(stored.stopRecord)
    }

    /// The node ledger is written first. Once it holds the stop the vault is
    /// stopped, also when the cell's own file could not be written, and the
    /// cell's record is written by a later call.
    func testAStopTheLedgerHoldsIsInEffectEvenWhenTheCellFileCannotBeWritten() async throws {
        let stage = try await makeStage()
        let (cell, owner, founder, operatorIdentity) = (stage.cell, stage.owner, stage.founder, stage.operatorIdentity)
        let roleValue = ValueType.object(try rolePayload(subject: founder, proposer: founder))

        storage.failWrites = true
        let answer = try await requestStop(on: cell, as: operatorIdentity, reason: Self.stopReason)
        XCTAssertEqual(answer[Operate.stopped], .bool(true))
        XCTAssertEqual(answer[Operate.recorded], .bool(true))
        XCTAssertNil(answer[Operate.receiptID], "the cell has no record of its own yet")
        XCTAssertNil(cell.stopRecord)
        XCTAssertNotNil(try ledgerStop())
        await assertVaultError(.stopped, "propose after a stop only the ledger holds") {
            try await cell.set(keypath: OrganizationVaultCellContract.propose, value: roleValue, requester: owner)
        }
        var state = try await vaultState(cell, as: owner)
        XCTAssertEqual(state[Field.stopped], .bool(true))

        // A restart finds the stop in the ledger. The cell's file says nothing.
        let restarted = try await restartVault(stage.definition)
        XCTAssertNil(restarted.stopRecord)
        state = try await vaultState(restarted, as: owner)
        XCTAssertEqual(state[Field.stopped], .bool(true))
        await assertVaultError(.stopped, "propose after the restart") {
            try await restarted.set(keypath: OrganizationVaultCellContract.propose, value: roleValue, requester: owner)
        }

        // Storage answers again, and the next request writes the cell's record.
        storage.failWrites = false
        let headBefore = ledgerHead()
        let later = try await requestStop(on: restarted, as: operatorIdentity, reason: Self.stopReason)
        let record = try XCTUnwrap(restarted.stopRecord)
        XCTAssertEqual(later[Operate.receiptID], .string(record.receiptID))
        XCTAssertEqual(ledgerHead(), headBefore, "the ledger held the stop already")
        let stored = try await storedVaultCell(uuid: restarted.uuid)
        XCTAssertEqual(stored.stopRecord, record)
    }

    /// A ledger that cannot be written does not keep the vault running: the
    /// cell's own record is the stop, and the answer says the ledger does
    /// not hold it.
    func testAStopIsNeverRefusedForWantOfALedger() async throws {
        let stage = try await makeStage()
        let (cell, owner, operatorIdentity) = (stage.cell, stage.owner, stage.operatorIdentity)

        shelf.failWrites = true
        let answer = try await requestStop(on: cell, as: operatorIdentity, reason: Self.stopReason)
        XCTAssertEqual(answer[Operate.stopped], .bool(true))
        XCTAssertEqual(answer[Operate.recorded], .bool(false))
        let record = try XCTUnwrap(cell.stopRecord)
        XCTAssertNil(try ledgerStop())
        var state = try await vaultState(cell, as: owner)
        XCTAssertEqual(state[Field.stopped], .bool(true))

        // After a write whose outcome is not known the ledger takes nothing
        // until the host has read what storage holds.
        shelf.failWrites = false
        let unread = try await requestStop(on: cell, as: operatorIdentity, reason: Self.stopReason)
        XCTAssertEqual(unread[Operate.recorded], .bool(false))
        XCTAssertNil(try ledgerStop())

        // Read again, the next request records the same stop there, with
        // the reason the cell holds.
        try await reopenLedger()
        let later = try await requestStop(on: cell, as: operatorIdentity, reason: "En annen grunn, senere.")
        XCTAssertEqual(later[Operate.recorded], .bool(true))
        XCTAssertEqual(later[Operate.receiptID], .string(record.receiptID))
        XCTAssertEqual(try ledgerStop()?.reason, Self.stopReason)
        XCTAssertEqual(cell.stopRecord, record)
        state = try await vaultState(cell, as: owner)
        XCTAssertEqual(state[Field.stopped], .bool(true))
    }

    /// Before the group exists the stop closes genesis.
    func testStopBeforeGenesisClosesGenesis() async throws {
        let early = try await makeStage(createGroup: false)
        try await requestStop(on: early.cell, as: early.operatorIdentity, reason: Self.stopReason)
        XCTAssertNotNil(early.cell.stopRecord)
        let storedData = try await storedSnapshotData(uuid: early.cell.uuid)
        XCTAssertNil(storedData)
        let seal = try await sealJSON(early.definition, signedBy: early.parties.founders)
        await assertVaultError(.stopped, "genesis in a stopped, empty vault") {
            try await early.cell.set(
                keypath: OrganizationVaultCellContract.genesis, value: self.genesisPayload(seal), requester: early.owner
            )
        }
        XCTAssertNil(early.cell.persistedSnapshotData)
        let state = try await vaultState(early.cell, as: early.owner)
        XCTAssertEqual(state[Field.phase], .string("awaitingGenesis"))
        XCTAssertEqual(state[Field.stopped], .bool(true))
    }

    /// A vault that restarts refused, because someone with the disk changed
    /// the snapshot, can still be stopped. The stop is stored beside those
    /// very bytes.
    func testStopInARefusedPhaseLeavesTheStoredSnapshotAsItWas() async throws {
        let stage = try await makeStage()
        let (owner, operatorIdentity) = (stage.owner, stage.operatorIdentity)
        let tampered = try changedSnapshot(stage.cell.persistedSnapshotData) { $0.credentialType = "EnAnnenType" }
        try await rewriteStoredSnapshot(of: stage.cell) { _ in tampered }
        let refused = try await restartVault(stage.definition)
        await assertPhase(refused, .refused(.credentialTypeNotExpected))

        try await requestStop(on: refused, as: operatorIdentity, reason: Self.stopReason)

        let stored = try await storedVaultCell(uuid: refused.uuid)
        XCTAssertNotNil(stored.stopRecord)
        XCTAssertEqual(stored.persistedSnapshotData, tampered, "a refused vault's stored bytes are written back unchanged")
        let state = try await vaultState(refused, as: owner)
        assertRefused(state, .credentialTypeNotExpected)
        XCTAssertEqual(state[Field.stopped], .bool(true))
        let operatorView = try await operateState(refused, as: operatorIdentity)
        XCTAssertEqual(operatorView[Operate.phase], .string("refused"))
        XCTAssertEqual(operatorView[Operate.refusal], .string(GroupEntityRefusal.credentialTypeNotExpected.rawValue))
        XCTAssertEqual(operatorView[Operate.stopped], .bool(true))
        XCTAssertEqual(Set(operatorView.keys), Self.operateStateFields)
    }

    /// The same when the stored snapshot field is not even bytes. The cell
    /// cannot hold such a field as bytes, and a stop must still write back
    /// what was found, not an empty field: the damaged content is the only
    /// evidence of what was on the disk.
    func testStopLeavesASnapshotFieldThatIsNotBytesAsItWasFound() async throws {
        let notBytes: [(String, Any)] = [
            ("a string that is not base64", "ikke base64 !!"),
            ("a number", 7),
            ("an object", ["schema": "haven.organization-vault-snapshot.v1", "journal": [1, 2]] as [String: Any]),
            ("a list", [1, "to", ["a": true]] as [Any]),
        ]
        for (name, value) in notBytes {
            let stage = try await makeStage()
            let (owner, operatorIdentity) = (stage.owner, stage.operatorIdentity)
            try await rewriteStoredField(of: stage.cell, "snapshotData", to: value)
            let foundField = try await storedVaultCellField(uuid: stage.cell.uuid, "snapshotData")
            let found = try XCTUnwrap(foundField, name)
            XCTAssertEqual(found, try jsonText(value), "\(name): the file holds the field as it was written")

            let refused = try await restartVault(stage.definition)
            await assertPhase(refused, .refused(.snapshotUndecodable), name)
            XCTAssertNil(refused.stopRecord, name)

            try await requestStop(on: refused, as: operatorIdentity, reason: Self.stopReason)

            let record = try XCTUnwrap(refused.stopRecord, name)
            let stored = try await storedVaultCell(uuid: refused.uuid)
            XCTAssertEqual(stored.stopRecord, record, name)
            var after = try await storedVaultCellField(uuid: refused.uuid, "snapshotData")
            XCTAssertEqual(after, found, "\(name): the stop wrote the field back as it was found")

            // The next start reads the same damaged field and the stop.
            let again = try await restartVault(stage.definition)
            XCTAssertEqual(again.stopRecord, record, name)
            let state = try await vaultState(again, as: owner)
            assertRefused(state, .snapshotUndecodable)
            XCTAssertEqual(state[Field.stopped], .bool(true), name)
            after = try await storedVaultCellField(uuid: again.uuid, "snapshotData")
            XCTAssertEqual(after, found, name)
        }
    }

    func testStopSurvivesARestart() async throws {
        let stage = try await makeStage()
        let (owner, founder, operatorIdentity) = (stage.owner, stage.founder, stage.operatorIdentity)
        let student = try await identity("student:ada")
        let waiting = try await propose(try rolePayload(subject: student, proposer: founder), in: stage.cell, as: owner)
        let waitingBundle = try await bundleJSON(waiting.proposal, approvedBy: [founder])
        try await requestStop(on: stage.cell, as: operatorIdentity, reason: Self.stopReason)
        let record = try XCTUnwrap(stage.cell.stopRecord)
        let snapshot = try XCTUnwrap(stage.cell.persistedSnapshotData)
        let roleValue = ValueType.object(try rolePayload(subject: student, proposer: founder))

        // A new process that is told of no stop and has no ledger open: the
        // vault is stopped from what its own file holds.
        var restarted = try await restartVault(stage.definition, withLedger: false, passingLedgerStop: false)
        XCTAssertFalse(restarted === stage.cell)
        XCTAssertEqual(restarted.stopRecord, record)
        XCTAssertEqual(restarted.persistedSnapshotData, snapshot)
        XCTAssertNil(host.entry(for: stage.definition.anchor)?.state.stop)
        var state = try await vaultState(restarted, as: owner)
        XCTAssertEqual(state[Field.phase], .string("ready"))
        XCTAssertEqual(state[Field.stopped], .bool(true))
        XCTAssertEqual(state[Field.journalCount], .integer(1))

        await assertVaultError(.stopped, "sign after a restart of a stopped vault") {
            try await self.sign(bundleJSON: waitingBundle, payloadJSON: waiting.payloadJSON, in: restarted, as: owner)
        }
        await assertVaultError(.stopped, "propose after a restart of a stopped vault") {
            try await restarted.set(keypath: OrganizationVaultCellContract.propose, value: roleValue, requester: owner)
        }

        // A new process that reads the stop from the ledger, after someone
        // with the disk took the stop out of the cell's file: still stopped.
        try await rewriteStoredField(of: restarted, "stop", to: nil)
        restarted = try await restartVault(stage.definition)
        XCTAssertNil(restarted.stopRecord, "the file no longer says so")
        state = try await vaultState(restarted, as: owner)
        XCTAssertEqual(state[Field.stopped], .bool(true), "the ledger does")
        await assertVaultError(.stopped, "sign with the cell's stop stripped") {
            try await self.sign(bundleJSON: waitingBundle, payloadJSON: waiting.payloadJSON, in: restarted, as: owner)
        }

        // Asked again, the stop is still the first one in the ledger, and
        // the cell gets a record of its own again.
        let inLedger = try ledgerStop()
        try await requestStop(on: restarted, as: operatorIdentity, reason: Self.stopReason)
        XCTAssertEqual(try ledgerStop(), inLedger)
        XCTAssertNotNil(restarted.stopRecord)
        let operatorView = try await operateState(restarted, as: operatorIdentity)
        XCTAssertEqual(operatorView[Operate.stopped], .bool(true))
        XCTAssertEqual(operatorView[Operate.stoppedAt], .string(try XCTUnwrap(restarted.stopRecord).at))
        XCTAssertEqual(operatorView[Operate.recorded], .bool(true))
    }

    /// The cell file as it was before the stop, put back by someone with the
    /// disk, does not lift the stop.
    func testRestoringTheCellFileFromBeforeTheStopDoesNotLiftIt() async throws {
        let stage = try await makeStage()
        let (owner, founder, operatorIdentity) = (stage.owner, stage.founder, stage.operatorIdentity)
        let before = try XCTUnwrap(storage.storedBytes(uuid: stage.cell.uuid))
        try await requestStop(on: stage.cell, as: operatorIdentity, reason: Self.stopReason)
        XCTAssertNotEqual(storage.storedBytes(uuid: stage.cell.uuid), before)

        storage.replaceStoredBytes(uuid: stage.cell.uuid, with: before)
        let restarted = try await restartVault(stage.definition)
        XCTAssertNil(restarted.stopRecord)
        let state = try await vaultState(restarted, as: owner)
        XCTAssertEqual(state[Field.phase], .string("ready"))
        XCTAssertEqual(state[Field.stopped], .bool(true))
        let roleValue = ValueType.object(try rolePayload(subject: founder, proposer: founder))
        await assertVaultError(.stopped, "propose on the restored file") {
            try await restarted.set(keypath: OrganizationVaultCellContract.propose, value: roleValue, requester: owner)
        }
    }

    // MARK: The resume

    func testResumeLiftsAStopTheLedgerHoldsAndTheVaultServesAgain() async throws {
        let stage = try await makeStage()
        let (cell, owner, founder, operatorIdentity) = (stage.cell, stage.owner, stage.founder, stage.operatorIdentity)
        let student = try await identity("student:ada")

        // Not stopped: a resume changes nothing and writes nothing.
        let request = operatorRequest(for: cell, grants: Self.operateGrants)
        request.signatories = [operatorIdentity]
        let contract = await cell.addAgreement(request, for: operatorIdentity)
        XCTAssertEqual(contract, .signed)
        var writes = storage.writeAttempts
        var head = ledgerHead()
        let idle = try await requestResume(on: cell, as: operatorIdentity)
        XCTAssertEqual(idle[Operate.stopped], .bool(false))
        XCTAssertEqual(storage.writeAttempts, writes)
        XCTAssertEqual(ledgerHead(), head)

        try await requestStop(on: cell, as: operatorIdentity, reason: Self.stopReason)
        let record = try XCTUnwrap(cell.stopRecord)

        // The cell owner cannot lift it.
        await assertDenied("operate.resume by the cell owner") {
            try await cell.set(keypath: OrganizationVaultCellContract.operateResume, value: .object([:]), requester: owner)
        }
        XCTAssertNotNil(cell.stopRecord)

        let events = GroupTestFlowCollector()
        let feed = try await cell.flow(requester: owner)
        events.cancellable = feed.sink(receiveCompletion: { _ in }, receiveValue: { events.append($0) })
        let answer = try await requestResume(on: cell, as: operatorIdentity)
        XCTAssertEqual(Set(answer.keys), Self.operateStateFields)
        XCTAssertEqual(answer[Operate.phase], .string("ready"))
        XCTAssertEqual(answer[Operate.stopped], .bool(false))
        XCTAssertEqual(answer[Operate.stoppedAt], .null)
        XCTAssertEqual(answer[Operate.recorded], .bool(false))

        // Lifted in the ledger, in the host's table and in the cell's file.
        XCTAssertNil(try ledgerStop())
        XCTAssertNil(host.entry(for: stage.definition.anchor)?.state.stop)
        XCTAssertNil(cell.stopRecord)
        let stored = try await storedVaultCell(uuid: cell.uuid)
        XCTAssertNil(stored.stopRecord)
        try await withTimeout(seconds: 20, "no vault.operate.resumed event reached the feed") {
            while events.elements.isEmpty {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
        }
        let event = try XCTUnwrap(events.elements.first)
        XCTAssertEqual(event.topic, OrganizationVaultCell.resumedTopic)
        guard case .object(let content) = event.content else {
            return XCTFail("the event carries no object: \(event.content)")
        }
        XCTAssertEqual(content, [Operate.receiptID: .string(record.receiptID)])

        // The vault serves again.
        var state = try await vaultState(cell, as: owner)
        XCTAssertEqual(state[Field.phase], .string("ready"))
        XCTAssertEqual(state[Field.stopped], .bool(false))
        try await issueRole(to: student, approvedBy: [founder], in: cell, as: owner)
        state = try await vaultState(cell, as: owner)
        XCTAssertEqual(state[Field.journalCount], .integer(2))

        // A resume asked twice lifts once.
        writes = storage.writeAttempts
        head = ledgerHead()
        try await requestResume(on: cell, as: operatorIdentity)
        XCTAssertEqual(storage.writeAttempts, writes)
        XCTAssertEqual(ledgerHead(), head)

        // And a restart finds no stop anywhere.
        let restarted = try await restartVault(stage.definition)
        state = try await vaultState(restarted, as: owner)
        XCTAssertEqual(state[Field.phase], .string("ready"))
        XCTAssertEqual(state[Field.stopped], .bool(false))
        XCTAssertEqual(state[Field.journalCount], .integer(2))

        // It can be stopped and resumed again.
        try await requestStop(on: restarted, as: operatorIdentity, reason: Self.stopReason)
        try await requestResume(on: restarted, as: operatorIdentity)
        XCTAssertNil(try ledgerStop())
    }

    /// A resumed vault is built and verified from what storage holds, not
    /// from what the process held while it was stopped: bytes changed on
    /// the disk meanwhile are found, and are left as found.
    func testResumeVerifiesTheVaultFromStorageBeforeItServes() async throws {
        let stage = try await makeStage()
        let (cell, owner, founder, operatorIdentity) = (stage.cell, stage.owner, stage.founder, stage.operatorIdentity)
        try await requestStop(on: cell, as: operatorIdentity, reason: Self.stopReason)
        await assertPhase(cell, .ready)

        let tampered = try changedSnapshot(cell.persistedSnapshotData) { $0.credentialType = "EnAnnenType" }
        try await rewriteStoredSnapshot(of: cell) { _ in tampered }
        await assertPhase(cell, .ready, "the running, stopped vault has not read storage again")

        let answer = try await requestResume(on: cell, as: operatorIdentity)
        XCTAssertEqual(answer[Operate.stopped], .bool(false))
        XCTAssertEqual(answer[Operate.phase], .string("refused"))
        XCTAssertEqual(answer[Operate.refusal], .string(GroupEntityRefusal.credentialTypeNotExpected.rawValue))
        let state = try await vaultState(cell, as: owner)
        assertRefused(state, .credentialTypeNotExpected)
        let roleValue = ValueType.object(try rolePayload(subject: founder, proposer: founder))
        await assertVaultError(.notReady(.credentialTypeNotExpected), "propose on the resumed vault") {
            try await cell.set(keypath: OrganizationVaultCellContract.propose, value: roleValue, requester: owner)
        }
        let stored = try await storedVaultCell(uuid: cell.uuid)
        XCTAssertEqual(stored.persistedSnapshotData, tampered, "the bytes found are the bytes left")
        XCTAssertNil(stored.stopRecord)
    }

    /// A stop only the cell holds was never recorded by the node, so the
    /// node cannot record lifting it: the cell stays stopped until the stop
    /// is in the ledger.
    func testAStopTheLedgerNeverHeldIsNotLifted() async throws {
        let stage = try await makeStage()
        let (cell, owner, operatorIdentity) = (stage.cell, stage.owner, stage.operatorIdentity)
        shelf.failWrites = true
        try await requestStop(on: cell, as: operatorIdentity, reason: Self.stopReason)
        let record = try XCTUnwrap(cell.stopRecord)
        XCTAssertNil(try ledgerStop())

        // The ledger cannot be written, and after that it is not known what
        // it holds.
        await assertVaultError(.notReady(.ledgerUnavailable), "resume with a ledger whose state is not known") {
            try await self.requestResume(on: cell, as: operatorIdentity)
        }
        XCTAssertEqual(cell.stopRecord, record)

        // The ledger answers, and holds no stop to lift.
        shelf.failWrites = false
        try await reopenLedger()
        let head = ledgerHead()
        await assertVaultError(.stopNotRecorded, "resume of a stop the ledger never held") {
            try await self.requestResume(on: cell, as: operatorIdentity)
        }
        XCTAssertEqual(OrganizationVaultCellError.stopNotRecorded.reasonCode, "stop_not_recorded")
        XCTAssertEqual(ledgerHead(), head, "nothing was recorded")
        XCTAssertEqual(cell.stopRecord, record)
        var state = try await vaultState(cell, as: owner)
        XCTAssertEqual(state[Field.stopped], .bool(true))
        let stored = try await storedVaultCell(uuid: cell.uuid)
        XCTAssertEqual(stored.stopRecord, record)

        // Recorded first, it is lifted.
        try await requestStop(on: cell, as: operatorIdentity, reason: Self.stopReason)
        XCTAssertNotNil(try ledgerStop())
        try await requestResume(on: cell, as: operatorIdentity)
        XCTAssertNil(cell.stopRecord)
        state = try await vaultState(cell, as: owner)
        XCTAssertEqual(state[Field.stopped], .bool(false))
    }

    /// With no ledger open on the host nothing is lifted.
    func testResumeIsRefusedWithoutANodeLedger() async throws {
        let stage = try await makeStage(withLedger: false)
        let (cell, owner, operatorIdentity) = (stage.cell, stage.owner, stage.operatorIdentity)
        let stopped = try await requestStop(on: cell, as: operatorIdentity, reason: Self.stopReason)
        XCTAssertEqual(stopped[Operate.recorded], .bool(false))
        let record = try XCTUnwrap(cell.stopRecord)

        await assertVaultError(.notReady(.ledgerUnavailable), "resume with no ledger") {
            try await self.requestResume(on: cell, as: operatorIdentity)
        }
        XCTAssertEqual(cell.stopRecord, record)
        let state = try await vaultState(cell, as: owner)
        XCTAssertEqual(state[Field.stopped], .bool(true))
    }

    /// The ledger records the resume first. If the cell's file then cannot
    /// be written, the cell's own stop record keeps the vault stopped.
    func testAResumeTheCellCannotStoreLeavesTheVaultStopped() async throws {
        let stage = try await makeStage()
        let (cell, owner, operatorIdentity) = (stage.cell, stage.owner, stage.operatorIdentity)
        try await requestStop(on: cell, as: operatorIdentity, reason: Self.stopReason)
        let record = try XCTUnwrap(cell.stopRecord)

        storage.failWrites = true
        await assertVaultError(.persistenceUnavailable, "resume with storage that takes nothing") {
            try await self.requestResume(on: cell, as: operatorIdentity)
        }
        XCTAssertNil(try ledgerStop(), "the ledger took the resume")
        XCTAssertEqual(cell.stopRecord, record)
        var state = try await vaultState(cell, as: owner)
        XCTAssertEqual(state[Field.stopped], .bool(true), "the cell's own record holds")

        // The way out is the way in: the stop is recorded again, and lifted.
        storage.failWrites = false
        await assertVaultError(.stopNotRecorded, "resume of what the ledger no longer holds") {
            try await self.requestResume(on: cell, as: operatorIdentity)
        }
        try await requestStop(on: cell, as: operatorIdentity, reason: Self.stopReason)
        try await requestResume(on: cell, as: operatorIdentity)
        XCTAssertNil(cell.stopRecord)
        state = try await vaultState(cell, as: owner)
        XCTAssertEqual(state[Field.stopped], .bool(false))
        XCTAssertEqual(state[Field.phase], .string("ready"))
    }

    // MARK: A stop that lands while another call waits

    /// The operator's stop, held inside the vault cell's gate at the point
    /// where the node ledger is about to take the record. The cell's own
    /// file takes nothing, so when the stop returns the ledger and the
    /// host's table are the only places that hold it.
    private func stopHeldInsideTheGate(
        _ stage: Stage
    ) async throws -> Task<ValueType?, Error> {
        let (cell, operatorIdentity) = (stage.cell, stage.operatorIdentity)
        let request = operatorRequest(for: cell, grants: Self.operateGrants)
        request.signatories = [operatorIdentity]
        let contract = await cell.addAgreement(request, for: operatorIdentity)
        XCTAssertEqual(contract, .signed)
        let payload = stopPayload(Self.stopReason)
        shelf.holdSignatures = true
        let stop = Task {
            try await cell.set(
                keypath: OrganizationVaultCellContract.operateStop, value: payload, requester: operatorIdentity)
        }
        let shelf = try XCTUnwrap(self.shelf)
        try await withTimeout(seconds: 20, "the stop never reached the ledger") {
            while shelf.waitingSignatures == 0 {
                try await Task.sleep(nanoseconds: 2_000_000)
            }
        }
        return stop
    }

    /// Lets the held stop go on, with a cell file that cannot be written.
    private func finishHeldStop(_ stop: Task<ValueType?, Error>) async throws {
        storage.failWrites = true
        shelf.holdSignatures = false
        let answer = try await stop.value
        storage.failWrites = false
        guard case .object(let state)? = answer else {
            return XCTFail("the stop did not answer: \(String(describing: answer))")
        }
        XCTAssertEqual(state[Operate.stopped], .bool(true))
        XCTAssertEqual(state[Operate.recorded], .bool(true))
        XCTAssertNil(state[Operate.receiptID], "the cell has no record of its own")
    }

    /// A `sign` that was admitted before the stop and waited for the gate
    /// behind it signs nothing: what the table says is read after the gate
    /// is taken, not before the wait.
    func testASignThatWaitedBehindAStopSeesTheStopOnlyTheLedgerHolds() async throws {
        let stage = try await makeStage()
        let (cell, owner, founder) = (stage.cell, stage.owner, stage.founder)
        let student = try await identity("student:ada")
        let proposed = try await propose(try rolePayload(subject: student, proposer: founder), in: cell, as: owner)
        let bundle = try await bundleJSON(proposed.proposal, approvedBy: [founder])
        let payload = signPayload(bundleJSON: bundle, payloadJSON: proposed.payloadJSON)

        defer { shelf.holdSignatures = false }
        let stop = try await stopHeldInsideTheGate(stage)
        let waiting = Task {
            try await cell.set(keypath: OrganizationVaultCellContract.sign, value: payload, requester: owner)
        }
        // Admitted: it has read its group and is on its way to the gate.
        try await withTimeout(seconds: 20, "the sign was never admitted") {
            while cell.signInFlight == false {
                try await Task.sleep(nanoseconds: 2_000_000)
            }
        }
        try await finishHeldStop(stop)

        do {
            let signed = try await waiting.value
            XCTFail("the vault signed after the operator was told it is stopped: \(String(describing: signed))")
        } catch let error as OrganizationVaultCellError {
            XCTAssertEqual(error, .stopped)
        }
        XCTAssertNil(cell.stopRecord, "only the ledger and the table hold the stop")
        let stored = try await storedSnapshot(of: cell)
        XCTAssertEqual(stored.issued.count, 0, "nothing was issued")
        XCTAssertEqual(stored.journal.count, 1)
    }

    /// The same for `genesis` on a group that does not exist yet.
    func testAGenesisThatWaitedBehindAStopCreatesNothing() async throws {
        let stage = try await makeStage(createGroup: false)
        let (cell, owner) = (stage.cell, stage.owner)
        let seal = try await sealJSON(stage.definition, signedBy: stage.parties.founders)
        let payload = genesisPayload(seal)

        defer { shelf.holdSignatures = false }
        let stop = try await stopHeldInsideTheGate(stage)
        let waiting = Task {
            try await cell.set(keypath: OrganizationVaultCellContract.genesis, value: payload, requester: owner)
        }
        // Nothing tells that a genesis call has reached the gate. Given
        // time, it has. If it has not, it sees the stop either way.
        try await Task.sleep(nanoseconds: 400_000_000)
        try await finishHeldStop(stop)

        do {
            let created = try await waiting.value
            XCTFail("the group was created after the stop: \(String(describing: created))")
        } catch let error as OrganizationVaultCellError {
            XCTAssertEqual(error, .stopped)
        }
        let stored = try await storedSnapshotData(uuid: cell.uuid)
        XCTAssertNil(stored, "no group was written")
    }

    /// The same for `propose`, which waits for the gate only when the vault
    /// has to be built again from storage first.
    func testAProposeThatWaitedBehindAStopProposesNothing() async throws {
        let stage = try await makeStage()
        let (cell, owner, founder) = (stage.cell, stage.owner, stage.founder)
        let student = try await identity("student:ada")
        let role = ValueType.object(try rolePayload(subject: student, proposer: founder))
        let proposed = try await propose(try rolePayload(subject: student, proposer: founder), in: cell, as: owner)
        let bundle = try await bundleJSON(proposed.proposal, approvedBy: [founder])
        // A store that failed: the next call builds the vault from storage.
        front.dropWrites = true
        await assertVaultError(.persistenceUnavailable, "sign while storage keeps nothing") {
            try await self.sign(bundleJSON: bundle, payloadJSON: proposed.payloadJSON, in: cell, as: owner)
        }
        front.dropWrites = false
        await assertPhase(cell, .storeFailed)

        defer { shelf.holdSignatures = false }
        let stop = try await stopHeldInsideTheGate(stage)
        let waiting = Task {
            try await cell.set(keypath: OrganizationVaultCellContract.propose, value: role, requester: owner)
        }
        try await Task.sleep(nanoseconds: 400_000_000)
        try await finishHeldStop(stop)

        do {
            let answered = try await waiting.value
            XCTFail("the vault proposed after the stop: \(String(describing: answered))")
        } catch let error as OrganizationVaultCellError {
            XCTAssertEqual(error, .stopped)
        }
    }

    // MARK: A stop the configuration holds

    /// The ledger holds an operator's stop, and the node's configuration
    /// names the group as stopped too. A resume through the operator
    /// contract lifts the ledger's stop and the cell's record. The
    /// configuration's stop is not the contract's to lift.
    func testAResumeDoesNotLiftAStopTheConfigurationHolds() async throws {
        let stage = try await makeStage()
        let (owner, founder, operatorIdentity) = (stage.owner, stage.founder, stage.operatorIdentity)
        try await requestStop(on: stage.cell, as: operatorIdentity, reason: Self.stopReason)
        XCTAssertNotNil(try ledgerStop())

        let configured = GroupTableStop(reason: "Stoppet i konfigurasjonen.", at: "2026-12-02T08:00:00Z")
        let cell = try await restartVault(stage.definition, configuredStop: configured)
        XCTAssertNotNil(cell.stopRecord)
        let request = operatorRequest(for: cell, grants: Self.operateGrants)
        request.signatories = [operatorIdentity]
        let contract = await cell.addAgreement(request, for: operatorIdentity)
        XCTAssertEqual(contract, .signed)

        let answer = try await cell.set(
            keypath: OrganizationVaultCellContract.operateResume, value: .object([:]), requester: operatorIdentity)
        guard case .object(let resumed)? = answer else {
            return XCTFail("the resume did not answer: \(String(describing: answer))")
        }
        XCTAssertEqual(resumed[Operate.stopped], .bool(true), "the configuration still stops the group")
        XCTAssertEqual(resumed[Operate.recorded], .bool(false), "the ledger's stop is lifted")
        XCTAssertEqual(resumed[Operate.stoppedAt], .string(configured.at))
        XCTAssertNil(try ledgerStop())
        XCTAssertNil(cell.stopRecord)
        XCTAssertEqual(host.entry(for: stage.definition.anchor)?.state.configuredStop, configured)

        let state = try await vaultState(cell, as: owner)
        XCTAssertEqual(state[Field.stopped], .bool(true))
        let student = try await identity("student:ada")
        let role = ValueType.object(try rolePayload(subject: student, proposer: founder))
        await assertVaultError(.stopped, "propose under a configured stop") {
            try await cell.set(keypath: OrganizationVaultCellContract.propose, value: role, requester: owner)
        }

        // With the configuration's stop alone there is nothing in the ledger
        // to lift, and asking again says so.
        await assertVaultError(.stopNotRecorded, "resume of a stop only the configuration holds") {
            try await cell.set(
                keypath: OrganizationVaultCellContract.operateResume, value: .object([:]), requester: operatorIdentity)
        }
        let after = try await operateState(cell, as: operatorIdentity)
        XCTAssertEqual(after[Operate.stopped], .bool(true))

        // Once configuration no longer names the group, a restart serves.
        let cleared = try await restartVault(stage.definition)
        let clearedState = try await vaultState(cleared, as: owner)
        XCTAssertEqual(clearedState[Field.stopped], .bool(false))
        XCTAssertEqual(clearedState[Field.phase], .string("ready"))
    }

    // MARK: A host object the application let go

    /// The application built its host, registered its groups and kept no
    /// reference. Stops and resumes are still recorded in the node ledger:
    /// what records them lives with the resolver's table.
    func testStopsAndResumesAreRecordedAfterTheHostObjectIsLetGo() async throws {
        let stage = try await makeStage()
        let (cell, owner, operatorIdentity) = (stage.cell, stage.owner, stage.operatorIdentity)
        weak var released = host
        host = nil
        XCTAssertNil(released, "nothing else keeps the host object")

        let stopped = try await requestStop(on: cell, as: operatorIdentity, reason: Self.stopReason)
        XCTAssertEqual(stopped[Operate.recorded], .bool(true))
        XCTAssertNotNil(try ledgerStop(), "the node ledger holds the stop")
        let resumed = try await requestResume(on: cell, as: operatorIdentity)
        XCTAssertEqual(resumed[Operate.stopped], .bool(false))
        XCTAssertNil(try ledgerStop())
        let state = try await vaultState(cell, as: owner)
        XCTAssertEqual(state[Field.phase], .string("ready"))
    }
}
