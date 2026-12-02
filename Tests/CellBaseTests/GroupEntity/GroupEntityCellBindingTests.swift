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

/// A cell that counts what it is asked and answers nothing of use. It stands
/// at the vault's name where the group's vault should be.
final class GroupSpyCell: GeneralCell {
    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        func note() {
            lock.lock()
            count += 1
            lock.unlock()
        }

        var value: Int {
            lock.lock()
            defer { lock.unlock() }
            return count
        }
    }

    let calls = Counter()

    override func get(keypath: String, requester: Identity) async throws -> ValueType {
        calls.note()
        return .object([OrganizationVaultCell.StateField.phase: .string("ready")])
    }

    override func set(keypath: String, value: ValueType, requester: Identity) async throws -> ValueType? {
        calls.note()
        return .null
    }

    override func getOwner(requester: Identity) async throws -> Identity {
        calls.note()
        return try await super.getOwner(requester: requester)
    }
}

// G13: a group cell is bound to its own vault. Before every call into the
// vault it holds the cell the resolver returns at the vault's name to the
// UUID and the owner the host recorded, and it is itself the group cell only
// when the host recorded its UUID as such.
final class GroupEntityCellBindingTests: GroupEntityCellTestCase {
    private func refusalCode(of error: Error) -> String {
        if let error = error as? GroupEntityCellError { return error.reasonCode }
        return "\(error)"
    }

    func testAnotherCellAtTheVaultNameIsRefusedBeforeAnyCallReachesIt() async throws {
        let stage = try await makeGroupStage()
        let (group, founder) = (stage.group, stage.founder)
        let student = try await identity("student:ada", displayName: "Ada")
        let journal = try await vaultJournalCount(stage)

        // Another cell owned by the group's own identity takes the vault's
        // name on the resolver.
        let spy = await GroupSpyCell(owner: stage.cellOwner)
        await resolver.unregisterEmitCell(uuid: stage.vault.uuid)
        try await resolver.registerNamedEmitCell(
            name: stage.definition.names.vault, emitCell: spy, identity: stage.cellOwner)
        let atTheName = await resolver.liveNamedCell(named: stage.definition.names.vault)
        XCTAssertTrue(atTheName === spy, "the premise: the spy is what the resolver returns at the vault's name")

        // The group says why, to a founder, and asks the spy nothing.
        let state = try await groupState(group, as: founder)
        assertGroupRefused(state, .vaultBindingMismatch)
        do {
            _ = try await group.set(
                keypath: GroupEntityContract.proposalCreate,
                value: .object(try roleRequest(subject: student)),
                requester: founder
            )
            XCTFail("a proposal was taken while another cell held the vault's name")
        } catch {
            XCTAssertEqual(refusalCode(of: error), GroupEntityRefusal.vaultBindingMismatch.rawValue)
        }
        _ = try? await group.get(keypath: GroupEntityContract.log, requester: founder)
        XCTAssertEqual(spy.calls.value, 0, "a call reached the cell at the vault's name")

        // The group's own vault back at its name: the group is as it was.
        await resolver.unregisterEmitCell(uuid: spy.uuid)
        try await resolver.registerNamedEmitCell(
            name: stage.definition.names.vault, emitCell: stage.vault, identity: stage.cellOwner)
        let again = try await groupState(group, as: founder)
        XCTAssertEqual(again[GroupState.phase], .string("ready"))
        let after = try await vaultJournalCount(stage)
        XCTAssertEqual(after, journal)
        XCTAssertEqual(spy.calls.value, 0)
    }

    func testACellTheHostDidNotRecordIsNotTheGroupCell() async throws {
        let parties = try await makeParties()
        let definition = try groupDefinition(parties)
        freshAuthVerifier = StubFreshAuthVerifier()
        let vaultCell = try await startFresh(definition)
        let founder = try XCTUnwrap(parties.founders.first)
        let none = try await host.registerGroupCell(definition, plan: .none)
        XCTAssertNil(none.cell)
        XCTAssertNil(none.refusal)

        // A group cell on the same resolver with the group's owner key, and
        // no group cell recorded yet.
        try await resolver.addCellResolve(
            name: "SecondGroup",
            cellScope: .scaffoldUnique,
            persistency: .persistant,
            identityDomain: "test:unregistered-group",
            owner: parties.cellOwner,
            ownerPolicy: .strict,
            type: GroupEntityCell.self
        )
        let made = try await resolver.cellAtEndpoint(endpoint: "cell:///SecondGroup", requester: parties.cellOwner)
        let other = try XCTUnwrap(made as? GroupEntityCell)
        guard case .unbound(.notRegistered, _) = await other.binding() else {
            return XCTFail("a group cell nobody recorded found a group")
        }
        let probe = try await other.get(keypath: GroupEntityContract.admission, requester: founder)
        XCTAssertEqual(probe, .bool(false))
        let contract = await admit(founder, to: other)
        XCTAssertEqual(contract, .rejected)

        // The host records its own group cell. The other stays refused.
        let registered = try await host.registerGroupCell(definition, plan: .create)
        let group = try XCTUnwrap(registered.cell)
        XCTAssertNotEqual(group.uuid, other.uuid)
        guard case .unbound(.groupBindingMismatch, _) = await other.binding() else {
            return XCTFail("a group cell the host did not record is bound")
        }
        let otherAgain = await admit(founder, to: other)
        XCTAssertEqual(otherAgain, .rejected)

        // The recorded one is the group's, and the vault is untouched by the
        // other.
        let vault = try await vaultState(vaultCell, as: parties.cellOwner)
        XCTAssertEqual(vault[OrganizationVaultCell.StateField.phase], .string("awaitingGenesis"))
        let admitted = await admit(founder, to: group)
        XCTAssertEqual(admitted, .signed)
        let state = try await groupState(group, as: founder)
        XCTAssertEqual(state[GroupState.phase], .string("awaitingGenesis"))
    }
}
