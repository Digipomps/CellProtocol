// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
@_spi(Testing) @testable import CellBase

/// A shared name and the Cell stored under it cannot come apart. Creating the
/// two is one operation, and a name whose Cell cannot be found is an error,
/// never a reason to hand out a new, empty Cell.
final class SharedCellRegisterTests: XCTestCase {
    private let resolver = CellResolver.sharedInstance
    private let vault = MockIdentityVault()
    private let domain = "shared-register-scaffold"
    private var previousVault: IdentityVaultProtocol?
    private var previousResolver: CellResolverProtocol?
    private var previousDocumentRootPath: String?
    private var previousTypedCellUtility: TypedCellUtility?
    private var previousGlobalTypedCellUtility: TypedCellProtocol?
    private var root: URL!

    override func setUp() async throws {
        try await super.setUp()
        previousVault = CellBase.defaultIdentityVault
        previousResolver = CellBase.defaultCellResolver
        previousDocumentRootPath = CellBase.documentRootPath
        previousTypedCellUtility = resolver.tcUtility
        previousGlobalTypedCellUtility = CellBase.typedCellUtility
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("shared-register-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        CellBase.defaultIdentityVault = vault
        CellBase.defaultCellResolver = resolver
        CellBase.documentRootPath = root.path
        await resolver.resetRuntimeStateForTesting()
        useStorage(PlainFileCellStorage(root: root))
    }

    override func tearDown() async throws {
        await resolver.resetRuntimeStateForTesting()
        CellBase.defaultIdentityVault = previousVault
        CellBase.defaultCellResolver = previousResolver
        CellBase.documentRootPath = previousDocumentRootPath
        resolver.tcUtility = previousTypedCellUtility
        CellBase.typedCellUtility = previousGlobalTypedCellUtility
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    // MARK: Name and data stay together

    func testStoredCellIsFoundAfterRestartWithoutHostRestore() async throws {
        let (name, owner, first) = try await createSharedCell()
        try await restart(name)
        let again = try await resolve(name, owner)
        XCTAssertEqual(again.uuid, first.uuid)
        XCTAssertFalse(again === first, "loaded from disk, not from memory")
        XCTAssertEqual(try storedCellCount(), 1)
    }

    func testMissingStoredCellIsAnErrorNotANewCell() async throws {
        let (name, owner, first) = try await createSharedCell()
        try await restart(name)
        try FileManager.default.removeItem(at: root.appendingPathComponent(first.uuid))
        await assertUnavailable(name, owner)
        let mapped = await resolver.cellUUID(for: name)
        XCTAssertEqual(mapped, first.uuid, "the name is kept so the Cell can be recovered")
        XCTAssertEqual(try storedCellCount(), 0)
    }

    func testFailedWriteFailsCreationAndLeavesNoName() async throws {
        let owner = try await provision(domain)
        let name = uniqueName()
        useStorage(PlainFileCellStorage(root: root, failsWrites: true))
        try await register(name)
        await assertUnavailable(name, owner)
        let mapped = await resolver.cellUUID(for: name)
        XCTAssertNil(mapped)
        XCTAssertFalse(FileManager.default.fileExists(atPath: registerURL.path))

        useStorage(PlainFileCellStorage(root: root))
        _ = try await resolve(name, owner)
        XCTAssertEqual(try storedCellCount(), 1)
    }

    func testUnsavedNameFailsCreationAndLeavesNoData() async throws {
        let owner = try await provision(domain)
        let name = uniqueName()
        // The register's directory cannot be created: a file is in the way.
        let blocker = root.appendingPathComponent("blocked")
        try Data().write(to: blocker)
        CellBase.documentRootPath = blocker.path
        try await register(name)
        await assertUnavailable(name, owner)
        let mapped = await resolver.cellUUID(for: name)
        XCTAssertNil(mapped)
    }

    func testUnreadableRegisterRefusesNewCellsAndIsKept() async throws {
        let owner = try await provision(domain)
        let name = uniqueName()
        try Data("not json".utf8).write(to: registerURL)
        try await restart(name)
        await assertUnavailable(name, owner)
        XCTAssertEqual(try Data(contentsOf: registerURL), Data("not json".utf8))
    }

    func testMissingRegisterIsAnErrorWhenTheHostRequiresIt() async throws {
        let owner = try await provision(domain)
        let name = uniqueName()
        try await register(name)
        await resolver.requireSharedCellRegister(true)
        await assertUnavailable(name, owner)
        XCTAssertEqual(try storedCellCount(), 0)

        try await resolver.provisionSharedCellRegister()
        let created = try await resolve(name, owner)
        try await restart(name)
        await resolver.requireSharedCellRegister(true)
        let again = try await resolve(name, owner)
        XCTAssertEqual(again.uuid, created.uuid)
    }

    func testEphemeralSharedCellIsStillRecreatedAndNotRecorded() async throws {
        let owner = try await provision(domain)
        let name = uniqueName()
        try await register(name, persistency: .ephemeral)
        let first = try await resolve(name, owner)
        await resolver.resetRuntimeStateForTesting()
        try await register(name, persistency: .ephemeral)
        let second = try await resolve(name, owner)
        XCTAssertNotEqual(first.uuid, second.uuid)
        XCTAssertFalse(FileManager.default.fileExists(atPath: registerURL.path))
    }

    // MARK: Concurrency

    func testConcurrentFirstRequestsCreateOneCell() async throws {
        let owner = try await provision(domain)
        let name = uniqueName()
        try await register(name)
        let cells = try await resolveConcurrently(name, owner)
        XCTAssertEqual(Set(cells.map(\.uuid)).count, 1)
        XCTAssertEqual(try storedCellCount(), 1)
        XCTAssertEqual(try storedNames(), [name: cells[0].uuid])
    }

    func testConcurrentLoadsAfterRestartShareOneInstance() async throws {
        let (name, owner, _) = try await createSharedCell()
        try await restart(name)
        let cells = try await resolveConcurrently(name, owner)
        XCTAssertEqual(Set(cells.map { ObjectIdentifier($0) }).count, 1, "two live copies would overwrite each other")
    }

    // MARK: Nobody can take a name over

    func testHostTableCannotRemoveOrMoveAStoredName() async throws {
        let (name, owner, first) = try await createSharedCell()
        await resolver.setNamedCells([:], requester: owner)
        await resolver.setNamedCells([name: UUID().uuidString], requester: owner)
        try await restart(name)
        await resolver.setNamedCells([name: UUID().uuidString], requester: owner)
        let again = try await resolve(name, owner)
        XCTAssertEqual(again.uuid, first.uuid)
        XCTAssertEqual(try storedNames(), [name: first.uuid])
    }

    func testAnotherCellCannotBeRegisteredUnderAStoredName() async throws {
        let (name, owner, first) = try await createSharedCell()
        try await restart(name)
        let other = await GeneralCell(owner: owner)
        do {
            try await resolver.registerNamedEmitCell(name: name, emitCell: other, scope: .scaffoldUnique, identity: owner)
            XCTFail("the name belongs to a stored Cell")
        } catch CellSetupError.persistedCellUnavailable {}
        let again = try await resolve(name, owner)
        XCTAssertEqual(again.uuid, first.uuid)
    }

    func testCellMadeByTheHostIsStoredTogetherWithItsName() async throws {
        let owner = try await provision(domain)
        let name = uniqueName()
        try await register(name)
        let made = await GeneralCell(owner: owner)
        try await resolver.registerNamedEmitCell(name: name, emitCell: made, scope: .scaffoldUnique, identity: owner)
        try await restart(name)
        let again = try await resolve(name, owner)
        XCTAssertEqual(again.uuid, made.uuid)
    }

    func testHostNamesAreAdoptedWhenTheResolveIsRegisteredLater() async throws {
        let (name, owner, first) = try await createSharedCell()
        try FileManager.default.removeItem(at: registerURL)
        await resolver.resetRuntimeStateForTesting()
        useStorage(PlainFileCellStorage(root: root))
        await resolver.setNamedCells([name: first.uuid], requester: owner)
        try await register(name)
        XCTAssertEqual(try storedNames(), [name: first.uuid])
        let again = try await resolve(name, owner)
        XCTAssertEqual(again.uuid, first.uuid)
    }

    func testLookupByUUIDDoesNotEnterTheNameTable() async throws {
        let (name, owner, first) = try await createSharedCell()
        try await restart(name)
        _ = try await resolve(first.uuid, owner)
        let names = await resolver.namedCells(requester: owner)
        XCTAssertEqual(names, [name: first.uuid])
    }

    func testUnloadingFromMemoryKeepsTheName() async throws {
        let (name, owner, first) = try await createSharedCell()
        await resolver.unregisterEmitCell(uuid: first.uuid)
        let again = try await resolve(name, owner)
        XCTAssertEqual(again.uuid, first.uuid)
    }

    // MARK: One live Cell when an owner and its members open it at the same time

    func testConcurrentColdOpenGivesOwnerAndMembersTheSameInstance() async throws {
        let (name, owner, members, uuid) = try await createCellWithMembers()
        let loads = ColdLoadProbeCell.Loads(delay: 100_000_000)
        ColdLoadProbeCell.loads = loads
        defer { ColdLoadProbeCell.loads = nil }

        let opened = try await withThrowingTaskGroup(of: Emit.self) { group in
            for _ in 0..<3 {
                group.addTask { try await self.resolve(name, owner) }
                for requester in [owner] + members {
                    group.addTask { try await self.resolve(uuid, requester) }
                }
            }
            return try await group.reduce(into: [Emit]()) { $0.append($1) }
        }

        let started = await loads.started
        XCTAssertGreaterThan(started, 1, "the loads must overlap, or this test proves nothing")
        XCTAssertEqual(Set(opened.map(ObjectIdentifier.init)).count, 1, "one stored Cell, one live copy")
        let live = await resolver.auditor.loadCellInstance(forUUID: uuid)
        XCTAssertTrue(live === opened[0])
    }

    // Access is decided by the live Cell. A copy read from disk before the owner
    // removed the member must not let that member in afterwards.
    func testMemberRemovedWhileItsColdLoadIsRunningIsRefused() async throws {
        let (_, owner, members, uuid) = try await createCellWithMembers()
        let loads = ColdLoadProbeCell.Loads(holdsFirst: true)
        ColdLoadProbeCell.loads = loads
        defer { ColdLoadProbeCell.loads = nil }

        let late = Task { try await self.resolve(uuid, members[0]) }
        while await loads.started == 0 { try await Task.sleep(nanoseconds: 5_000_000) }
        let live = try await resolve(uuid, owner)
        await (live as? GeneralCell)?.removeMember(member: members[0], requester: owner)
        await loads.release()

        do {
            _ = try await late.value
            XCTFail("a removed member must not get a Cell")
        } catch CellSetupError.ownerAuthorityUnavailable {}
        let other = try await resolve(uuid, members[1])
        XCTAssertTrue(other === live, "the other member keeps its access")
    }

    func testRemovedMemberStaysRemovedAfterRestart() async throws {
        let (name, owner, members, uuid) = try await createCellWithMembers()
        let live = try await resolve(uuid, owner)
        await (live as? GeneralCell)?.removeMember(member: members[0], requester: owner)

        try await restartOwned(name)
        do {
            _ = try await resolve(uuid, members[0])
            XCTFail("the owner's removal must outlive the process")
        } catch CellSetupError.ownerAuthorityUnavailable {}
        let other = try await resolve(uuid, members[1])
        XCTAssertEqual(other.uuid, uuid, "the other member keeps its access")
    }

    // MARK: Removal on request

    func testOnlyCellOwnerOrScaffoldOwnerCanRemoveAName() async throws {
        let (name, cellOwner, first) = try await createSharedCell()
        let stranger = try await provision("stranger")
        await assertRefusedRemoval(name, stranger)
        XCTAssertEqual(try storedNames(), [name: first.uuid])

        try await resolver.removeSharedCellName(name, requester: cellOwner)
        XCTAssertEqual(try storedNames(), [:])
        XCTAssertEqual(try storedCellCount(), 1, "removing a name does not delete the owner's data")
    }

    func testScaffoldOwnerCanRemoveANameWhoseCellIsMissing() async throws {
        let (name, cellOwner, first) = try await createSharedCell()
        let scaffoldOwner = try await provision("scaffold-owner")
        try await restart(name)
        try await resolver.setScaffoldOwner(scaffoldOwner)
        try FileManager.default.removeItem(at: root.appendingPathComponent(first.uuid))
        await assertRefusedRemoval(name, cellOwner)
        try await resolver.removeSharedCellName(name, requester: scaffoldOwner)
        let fresh = try await resolve(name, cellOwner)
        XCTAssertNotEqual(fresh.uuid, first.uuid)
    }

    func testScaffoldOwnerIsSetOnceAndGuardsTheNameTable() async throws {
        let scaffoldOwner = try await provision("scaffold-owner")
        let stranger = try await provision("stranger")
        try await resolver.setScaffoldOwner(scaffoldOwner)
        try await resolver.setScaffoldOwner(scaffoldOwner)
        do {
            try await resolver.setScaffoldOwner(stranger)
            XCTFail("the scaffold owner cannot be replaced")
        } catch CellSetupError.ownerAuthorityUnavailable {}

        await resolver.setNamedCells(["Injected": UUID().uuidString], requester: stranger)
        var names = await resolver.namedCells(requester: scaffoldOwner)
        XCTAssertEqual(names, [:])
        await resolver.setNamedCells(["Restored": "cell"], requester: scaffoldOwner)
        names = await resolver.namedCells(requester: scaffoldOwner)
        XCTAssertEqual(names, ["Restored": "cell"])
    }

    func testCellDeletedByItsOwnLifetimeReleasesItsName() async throws {
        let owner = try await provision(domain)
        let name = uniqueName()
        try await register(name, lifecyclePolicy: CellLifecyclePolicy(
            memoryTTL: nil, persistedDataTTL: 0.2, persistedDataExpiryAction: .deletePersistedData
        ))
        let first = try await resolve(name, owner)
        try await Task.sleep(nanoseconds: 400_000_000)
        await resolver.performLifecycleSweepNow()
        // The resolver's own periodic sweep may have taken the expiry just before
        // this one and still be deleting. Exactly one of them deletes; wait for it.
        let deadline = Date().addingTimeInterval(10)
        while try !storedNames().isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(first.uuid).path))
        XCTAssertEqual(try storedNames(), [:])
        let next = try await resolve(name, owner)
        XCTAssertNotEqual(next.uuid, first.uuid)
    }

    // MARK: Helpers

    private var registerURL: URL { root.appendingPathComponent(ResolverAuditor.sharedRegisterFileName) }
    private func uniqueName() -> String { "Shared-\(UUID().uuidString)-hub" }

    private func useStorage(_ storage: CellStorage) {
        let utility = TypedCellUtility(storage: storage)
        resolver.tcUtility = utility
        CellBase.typedCellUtility = utility
    }

    private func provision(_ context: String) async throws -> Identity {
        let identity = await vault.identity(for: context, makeNewIfNotFound: true)
        return try XCTUnwrap(identity)
    }

    private func register(
        _ name: String,
        persistency: Persistancy = .persistant,
        lifecyclePolicy: CellLifecyclePolicy? = nil
    ) async throws {
        try await resolver.addCellResolve(
            name: name,
            cellScope: .scaffoldUnique,
            persistency: persistency,
            identityDomain: domain,
            lifecyclePolicy: lifecyclePolicy,
            type: GeneralCell.self
        )
    }

    private func createSharedCell() async throws -> (String, Identity, Emit) {
        let owner = try await provision(domain)
        let name = uniqueName()
        try await register(name)
        return (name, owner, try await resolve(name, owner))
    }

    /// A stored Cell with an owner and two members, and nothing left in memory.
    private func createCellWithMembers() async throws -> (String, Identity, [Identity], String) {
        let owner = try await provision(domain)
        let members = [try await provision("member-a"), try await provision("member-b")]
        let name = uniqueName()
        try await registerOwned(name)
        let resolved = try await resolve(name, owner)
        let cell = try XCTUnwrap(resolved as? ColdLoadProbeCell)
        cell.agreementTemplate.addGrant("r---", for: "shared")
        for member in members {
            let agreement = Agreement(owner: owner)
            agreement.addGrant("r---", for: "shared")
            let admission = await cell.addAgreement(agreement, for: member, authorizedBy: owner)
            XCTAssertEqual(admission, .signed)
        }
        let stored = await resolver.persistCellSnapshot(cell)
        XCTAssertTrue(stored)
        try await restartOwned(name)
        return (name, owner, members, cell.uuid)
    }

    private func registerOwned(_ name: String) async throws {
        try await resolver.addCellResolve(name: name, cellScope: .identityUnique, persistency: .persistant,
                                          identityDomain: domain, type: ColdLoadProbeCell.self)
    }

    private func restartOwned(_ name: String) async throws {
        await resolver.resetRuntimeStateForTesting()
        useStorage(PlainFileCellStorage(root: root))
        try await registerOwned(name)
    }

    /// Memory is gone and the host restores nothing. Only the disk remains.
    private func restart(_ name: String) async throws {
        await resolver.resetRuntimeStateForTesting()
        useStorage(PlainFileCellStorage(root: root))
        try await register(name)
    }

    private func resolve(_ reference: String, _ requester: Identity) async throws -> Emit {
        try await resolver.cellAtEndpoint(endpoint: "cell:///\(reference)", requester: requester)
    }

    private func resolveConcurrently(_ name: String, _ requester: Identity) async throws -> [Emit] {
        try await withThrowingTaskGroup(of: Emit.self) { group in
            for _ in 0..<12 {
                group.addTask { try await self.resolve(name, requester) }
            }
            return try await group.reduce(into: [Emit]()) { $0.append($1) }
        }
    }

    private func assertUnavailable(_ name: String, _ requester: Identity, line: UInt = #line) async {
        do {
            _ = try await resolve(name, requester)
            XCTFail("expected an error, not a new Cell", line: line)
        } catch CellSetupError.persistedCellUnavailable {
        } catch {
            XCTFail("unexpected error \(error)", line: line)
        }
    }

    private func assertRefusedRemoval(_ name: String, _ requester: Identity, line: UInt = #line) async {
        do {
            try await resolver.removeSharedCellName(name, requester: requester)
            XCTFail("removal must be refused", line: line)
        } catch CellSetupError.ownerAuthorityUnavailable {
        } catch {
            XCTFail("unexpected error \(error)", line: line)
        }
    }

    private func storedNames() throws -> [String: String] {
        try JSONDecoder().decode([String: String].self, from: Data(contentsOf: registerURL))
    }

    private func storedCellCount() throws -> Int {
        try FileManager.default.contentsOfDirectory(atPath: root.path)
            .filter { UUID(uuidString: $0) != nil }.count
    }
}

/// Lets a test overlap cold loads: each load reports itself, then waits.
private final class ColdLoadProbeCell: GeneralCell {
    actor Loads {
        private(set) var started = 0
        private let delay: UInt64
        private var isHolding: Bool

        init(delay: UInt64 = 0, holdsFirst: Bool = false) {
            self.delay = delay
            isHolding = holdsFirst
        }

        func arrive() async {
            started += 1
            guard started == 1 || delay > 0 else { return }
            if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
            while isHolding { try? await Task.sleep(nanoseconds: 5_000_000) }
        }

        func release() { isHolding = false }
    }

    static var loads: Loads?

    required init(owner: Identity) async { await super.init(owner: owner) }
    required init(from decoder: Decoder) throws { try super.init(from: decoder) }

    override func installCellRuntimeBindingsForAccess() async throws {
        await Self.loads?.arrive()
    }
}

/// Cells as plain JSON files: `<root>/<uuid>/typedCell.json`.
private struct PlainFileCellStorage: CellStorage {
    enum StorageError: Error { case writeFailed, undecodable }
    let root: URL
    var failsWrites = false

    func loadEmitCell(with uuid: String, decoder: CellJSONCoder) throws -> Emit {
        let data = try Data(contentsOf: root.appendingPathComponent(uuid).appendingPathComponent("typedCell.json"))
        guard let cell = try decoder.decodeEmitCell(from: data) else { throw StorageError.undecodable }
        return cell
    }

    func loadEmitCell(at path: String, decoder: CellJSONCoder) throws -> Emit {
        try loadEmitCell(with: path, decoder: decoder)
    }

    func storeCell(cellName: String, cell: Codable, uuid: String) throws {
        guard failsWrites == false else { throw StorageError.writeFailed }
        let directory = root.appendingPathComponent(uuid)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try CellJSONCoder.encodeCell(cellClassName: cellName, cell: cell)
            .write(to: directory.appendingPathComponent("typedCell.json"), options: [.atomic])
    }
}
