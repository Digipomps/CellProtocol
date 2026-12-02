// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
import CellBaseTestSupport
@_spi(Testing) @testable import CellBase

// The premises of the rig in CellBaseTestSupport (`IsolatedGroupTestNode`,
// `withGroupTestTimeout`) that every restart and timeout in these suites
// stands on. If one of them failed, a restart test could pass on a cell it
// never read back.
//   a restart reads storage, not a cache     testARestartReadsFromStorageAndNotFromACachedInstance
//   a body that never returns                testWithTimeoutReportsABodyThatNeverReturns
//   a second resolver reads the first's      testSecondIsolatedResolverReadsTheFirstOnesStorageThroughTheNameMapping
//   no mapping, a new cell                   testWithoutTheNameMappingTheSecondResolverMakesANewCell
//   identity-scoped names carried too        testIdentityScopedNamesAreCarriedOverAsSharedOnesAre
//   a restart forgets process memory         testARestartForgetsTheStatusRegistryAndItsBindingOfTheLastProcess
//   no master key, no process                testWithoutACellMasterKeyNoProcessIsStarted
final class GroupTestRigTests: GroupVaultCellTestCase {

    private func registerProbe(
        on resolver: CellResolver, owner: Identity, scope: CellUsageScope = .scaffoldUnique
    ) async throws {
        try await resolver.addCellResolve(
            name: GroupRigProbeCell.cellName,
            cellScope: scope,
            persistency: .persistant,
            identityDomain: GroupRigProbeCell.identityDomain,
            owner: owner,
            type: GroupRigProbeCell.self
        )
    }

    /// The probe as a client asks for it on the rig's current process.
    private func probe(as requester: Identity) async throws -> GroupRigProbeCell {
        let cell = try await node.cell(named: GroupRigProbeCell.cellName, as: requester)
        return try XCTUnwrap(cell as? GroupRigProbeCell)
    }

    /// A first process with the probe registered, its note set and stored.
    private func storedProbe(_ note: String, owner: Identity) async throws -> (CellResolver, GroupRigProbeCell) {
        let first = try await node.restartResolver()
        try await registerProbe(on: first, owner: owner)
        let cell = try await probe(as: owner)
        cell.note = note
        let persisted = await first.persistCellSnapshot(cell)
        XCTAssertTrue(persisted)
        XCTAssertNotNil(storage.storedBytes(uuid: cell.uuid), "the probe was not written to the rig's storage")
        return (first, cell)
    }

    func testARestartReadsFromStorageAndNotFromACachedInstance() async throws {
        let owner = try await identity(GroupRigProbeCell.identityDomain)
        let (firstResolver, first) = try await storedProbe("stored", owner: owner)
        // Changed in memory only: a restart that handed back the instance
        // would show this.
        first.note = "only in memory"
        let loadsBefore = storage.loadAttempts

        let second = try await node.restartResolver(keepingNamedCells: true)
        XCTAssertFalse(second === firstResolver)
        XCTAssertTrue(node.resolver === second)
        XCTAssertNil(node.host, "a restart without a host carried the old host over")
        try await registerProbe(on: second, owner: owner)
        let restored = try await probe(as: owner)
        XCTAssertFalse(restored === first, "the restart handed back the instance in memory")
        XCTAssertEqual(restored.uuid, first.uuid)
        XCTAssertEqual(restored.note, "stored", "the restart did not read what storage holds")
        XCTAssertGreaterThan(storage.loadAttempts, loadsBefore, "the restart did not ask storage")

        // What storage holds is what the next process gets: other bytes
        // under the probe's UUID are read, not the instance before.
        restored.note = "written by the second process"
        let persisted = await second.persistCellSnapshot(restored)
        XCTAssertTrue(persisted)
        restored.note = "only in memory, again"
        _ = try await node.restartResolver(keepingNamedCells: true)
        try await registerProbe(on: try XCTUnwrap(node.resolver), owner: owner)
        let third = try await probe(as: owner)
        XCTAssertFalse(third === restored)
        XCTAssertEqual(third.note, "written by the second process")
    }

    /// The timeout helper must report a body that is stuck for good, which
    /// is the case it is there for: a wait that never resumes does not
    /// react to cancellation either.
    func testWithTimeoutReportsABodyThatNeverReturns() async throws {
        let gate = GroupMutationGate()
        await gate.acquire()
        let started = Date()
        do {
            try await withGroupTestTimeout(seconds: 0.2, "a wait on a gate nobody releases") {
                await gate.acquire()
            }
            XCTFail("the stuck body was reported as finished")
        } catch let timeout as GroupTestTimeout {
            XCTAssertEqual(timeout.what, "a wait on a gate nobody releases")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
        // Lets the stuck body end, so nothing is left waiting after the test.
        await gate.release()
        await gate.release()

        // A body that returns in time gives its value, and one that throws
        // gives its own error.
        let value = try await withGroupTestTimeout(seconds: 20, "a body that returns") { 7 }
        XCTAssertEqual(value, 7)
        do {
            try await withGroupTestTimeout(seconds: 20, "a body that throws") {
                throw GroupEntityTestFailure(what: "its own error")
            }
            XCTFail("no error")
        } catch let failure as GroupEntityTestFailure {
            XCTAssertEqual(failure.what, "its own error")
        }
        // The suites' own helper is the rig's.
        do {
            try await withTimeout(seconds: 0.2, "the suites' helper") {
                try await Task.sleep(nanoseconds: 60 * 1_000_000_000)
            }
            XCTFail("the suites' helper waited for the body")
        } catch let timeout as GroupEntityTestTimeout {
            XCTAssertEqual(timeout.what, "the suites' helper")
        }
    }

    /// A second isolated resolver on the same storage, given the first one's
    /// name mapping, resolves the same persisted cell by endpoint and reads
    /// what the first one stored.
    func testSecondIsolatedResolverReadsTheFirstOnesStorageThroughTheNameMapping() async throws {
        let owner = try await identity(GroupRigProbeCell.identityDomain)
        let (firstResolver, first) = try await storedProbe("kept across restart", owner: owner)
        let mapping = await firstResolver.namedCells(requester: owner)
        XCTAssertEqual(mapping[GroupRigProbeCell.cellName], first.uuid)

        let second = try await node.restartResolver(keepingNamedCells: true)
        XCTAssertFalse(second === firstResolver)
        let carried = await second.namedCells(requester: owner)
        XCTAssertEqual(carried[GroupRigProbeCell.cellName], first.uuid)
        try await registerProbe(on: second, owner: owner)
        let restored = try await probe(as: owner)
        XCTAssertFalse(restored === first, "the second resolver must load from storage, not share the instance")
        XCTAssertEqual(restored.uuid, first.uuid)
        XCTAssertEqual(restored.note, "kept across restart")
        let restoredOwner = try await restored.getOwner(requester: owner)
        XCTAssertEqual(restoredOwner.uuid, owner.uuid)
    }

    /// The other half of the premise: the name mapping is what carries the
    /// cell over. Without it the second resolver knows nothing of the stored
    /// cell and makes a new, empty one.
    func testWithoutTheNameMappingTheSecondResolverMakesANewCell() async throws {
        let owner = try await identity(GroupRigProbeCell.identityDomain)
        let (_, first) = try await storedProbe("left behind", owner: owner)

        let second = try await node.restartResolver()
        let carried = await second.namedCells(requester: owner)
        XCTAssertNil(carried[GroupRigProbeCell.cellName])
        try await registerProbe(on: second, owner: owner)
        let fresh = try await probe(as: owner)
        XCTAssertNotEqual(fresh.uuid, first.uuid)
        XCTAssertEqual(fresh.note, "")
        XCTAssertNotNil(storage.storedBytes(uuid: first.uuid), "the stored cell was taken away")
    }

    /// An orchestrator restores both of its name maps at boot. With
    /// `keepingNamedCells` the rig carries the identity-scoped one as well,
    /// so a cell each identity has of its own is read back, not made anew.
    func testIdentityScopedNamesAreCarriedOverAsSharedOnesAre() async throws {
        let owner = try await identity(GroupRigProbeCell.identityDomain)
        let first = try await node.restartResolver()
        try await registerProbe(on: first, owner: owner, scope: .identityUnique)
        let cell = try await probe(as: owner)
        cell.note = "the owner's own"
        let persisted = await first.persistCellSnapshot(cell)
        XCTAssertTrue(persisted)
        let mapping = await first.identityNamedCells(requester: owner)
        XCTAssertFalse(mapping.isEmpty, "the probe was not registered under an identity-scoped name")

        let second = try await node.restartResolver(keepingNamedCells: true)
        let carried = await second.identityNamedCells(requester: owner)
        XCTAssertEqual(carried, mapping)
        try await registerProbe(on: second, owner: owner, scope: .identityUnique)
        let restored = try await probe(as: owner)
        XCTAssertFalse(restored === cell)
        XCTAssertEqual(restored.uuid, cell.uuid, "the restart made a new cell for the identity")
        XCTAssertEqual(restored.note, "the owner's own")
    }

    /// A new process starts with an empty credential status registry that
    /// saves to no node anchor. A mark held in memory by the last process
    /// is gone, and the registry can be bound to another anchor.
    func testARestartForgetsTheStatusRegistryAndItsBindingOfTheLastProcess() async throws {
        let registry = CredentialStatusRegistry.shared
        let directories = (0..<2).map { _ in
            FileManager.default.temporaryDirectory
                .appendingPathComponent("group-rig-anchor-\(UUID().uuidString)", isDirectory: true)
        }
        for directory in directories {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        defer {
            for directory in directories {
                try? FileManager.default.removeItem(at: directory)
            }
        }
        _ = try await node.restartResolver()
        await registry.restoreHighWaterMarks(["did:test:group-rig": 3])
        try await GroupStatusHighWaterMarks.bind(registry, to: FileGroupNodeAnchorStore(directory: directories[0]))

        _ = try await node.restartResolver()
        let marks = await registry.highWaterMarks()
        XCTAssertEqual(marks, [:], "the last process's marks are still in memory")
        // Bound for its life to the first anchor, a registry that was not
        // forgotten refuses the second.
        try await GroupStatusHighWaterMarks.bind(registry, to: FileGroupNodeAnchorStore(directory: directories[1]))
        await IsolatedGroupTestNode.forgetProcessMemory()
    }

    /// The rig seals stored bytes under the key the test set, and under no
    /// other: with no key set, no process is started and none is derived.
    func testWithoutACellMasterKeyNoProcessIsStarted() async throws {
        let key = CellBase.persistedCellMasterKey
        CellBase.persistedCellMasterKey = nil
        defer { CellBase.persistedCellMasterKey = key }
        do {
            _ = try await node.restartResolver()
            XCTFail("a process was started with no cell master key")
        } catch let error as IsolatedGroupTestNodeError {
            XCTAssertEqual(error, .noCellMasterKey)
        }
        XCTAssertNil(node.resolver)
        XCTAssertNil(CellBase.persistedCellMasterKey, "a key was installed for the process")
        let custody = GroupTestCustody(vault: vault)
        do {
            _ = try await node.restart(adapters: node.adapters(custody: custody))
            XCTFail("a host was started with no cell master key")
        } catch let error as IsolatedGroupTestNodeError {
            XCTAssertEqual(error, .noCellMasterKey)
        }
        XCTAssertNil(node.host)
    }
}

/// A persistent cell with one stored field, used only to prove what a
/// restart in the rig carries over. It answers on no key.
final class GroupRigProbeCell: GeneralCell {
    static let cellName = "GroupRigProbe"
    static let identityDomain = "test:group-rig-probe"

    private enum CodingKeys: String, CodingKey { case note }
    private let lock = NSLock()
    private var storedNote: String

    required init(owner: Identity) async {
        storedNote = ""
        await super.init(owner: owner)
    }

    required init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        storedNote = try container.decodeIfPresent(String.self, forKey: .note) ?? ""
        try super.init(from: decoder)
    }

    override func encode(to encoder: Encoder) throws {
        try super.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(note, forKey: .note)
    }

    var note: String {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storedNote
        }
        set {
            lock.lock()
            storedNote = newValue
            lock.unlock()
        }
    }
}
