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

// The rig the vault cell suites stand on: one identity vault, and for every
// "process" a new isolated resolver with its own typed-cell utility on an
// in-memory storage, and one test host attached to it. A restart is a new
// resolver and a new host on the same stored bytes and the same node ledger.
//
// The process-wide defaults are set to things the group does not use: an
// empty identity vault and the shared resolver. A cell that reached for a
// process static would find nothing there.

/// An identity vault that can hold back or fail the signatures of one
/// identity, so a test can stand in the middle of a signing call. Everything
/// else goes straight to the vault it wraps, and every identity it hands out
/// signs through it. Nothing is blocked: a held signature waits in short
/// sleeps.
final class GroupTestIdentityVault: IdentityVaultProtocol, @unchecked Sendable {
    private let inner: EphemeralIdentityVault
    private let lock = NSLock()
    private var heldUUID: String?
    private var failingUUID: String?
    private var waiting = 0
    private var created: [String] = []

    init(wrapping inner: EphemeralIdentityVault) {
        self.inner = inner
    }

    func hold(_ identity: Identity) {
        lock.lock()
        heldUUID = identity.uuid
        lock.unlock()
    }

    func release() {
        lock.lock()
        heldUUID = nil
        lock.unlock()
    }

    /// From here on this identity's key does not answer: every signature
    /// asked of it throws, as when the key material is gone.
    func failSigning(of identity: Identity) {
        lock.lock()
        failingUUID = identity.uuid
        lock.unlock()
    }

    func restoreSigning() {
        lock.lock()
        failingUUID = nil
        lock.unlock()
    }

    /// Signatures that are being held back right now.
    var waitingCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return waiting
    }

    /// The contexts an identity was made for, in order. A lookup that finds
    /// nothing and makes nothing is not in it.
    var createdContexts: [String] {
        lock.lock()
        defer { lock.unlock() }
        return created
    }

    private func noteCreated(_ context: String) {
        lock.lock()
        created.append(context)
        lock.unlock()
    }

    private func isFailing(_ uuid: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return failingUUID == uuid
    }

    private func isHeld(_ uuid: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return heldUUID == uuid
    }

    private func addWaiting(_ change: Int) {
        lock.lock()
        waiting += change
        lock.unlock()
    }

    func identityVaultReference() async -> String? {
        await inner.identityVaultReference()
    }

    func initialize() async -> IdentityVaultProtocol {
        self
    }

    func addIdentity(identity: inout Identity, for identityContext: String) async {
        await inner.addIdentity(identity: &identity, for: identityContext)
        identity.identityVault = self
    }

    func identity(for identityContext: String, makeNewIfNotFound: Bool) async -> Identity? {
        let existed = await inner.identity(for: identityContext, makeNewIfNotFound: false) != nil
        guard let identity = await inner.identity(for: identityContext, makeNewIfNotFound: makeNewIfNotFound) else {
            return nil
        }
        if existed == false {
            noteCreated(identityContext)
        }
        identity.identityVault = self
        return identity
    }

    func identity(forUUID uuid: String) async -> Identity? {
        guard let identity = await inner.identity(forUUID: uuid) else { return nil }
        identity.identityVault = self
        return identity
    }

    func identityExistInVault(_ identity: Identity) async -> Bool {
        await inner.identityExistInVault(identity)
    }

    func identityDomainBinding(for identity: Identity) async -> IdentityDomainBinding? {
        await inner.identityDomainBinding(for: identity)
    }

    func saveIdentity(_ identity: Identity) async {
        await inner.saveIdentity(identity)
    }

    func signMessageForIdentity(messageData: Data, identity: Identity) async throws -> Data {
        if isFailing(identity.uuid) {
            throw GroupEntityTestFailure(what: "the key does not answer")
        }
        if isHeld(identity.uuid) {
            addWaiting(1)
            while isHeld(identity.uuid) {
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            addWaiting(-1)
        }
        return try await inner.signMessageForIdentity(messageData: messageData, identity: identity)
    }

    func verifySignature(signature: Data, messageData: Data, for identity: Identity) async throws -> Bool {
        try await inner.verifySignature(signature: signature, messageData: messageData, for: identity)
    }

    func randomBytes64() async -> Data? {
        await inner.randomBytes64()
    }

    func aquireKeyForTag(tag: String) async throws -> (key: String, iv: String) {
        try await inner.aquireKeyForTag(tag: tag)
    }
}

struct GroupEntityTestFailure: Error, CustomStringConvertible {
    var what: String
    var description: String { what }
}

/// Custody that answers as the software custody it wraps until a test tells
/// it otherwise: after a number of calls it starts refusing with one error.
/// Lets a test get past the host's own check at registration and fail the
/// cell's check at start, as a key that went away in between would.
final class GroupTestCustody: OrganizationKeyCustodyProviding, @unchecked Sendable {
    private let base: SoftwareTestKeyCustody
    private let lock = NSLock()
    private var calls = 0
    private var failure: (afterCalls: Int, error: GroupKeyCustodyError)?
    private var sealedCalls = 0

    /// With `durable` false the custody says its keys may not outlive a
    /// restart, as a host states for a key store held in memory.
    init(vault: IdentityVaultProtocol, durable: Bool = true) {
        base = SoftwareTestKeyCustody(vault: vault, durable: durable, acknowledging: .exportableTestKey)
    }

    var durability: GroupKeyDurability { base.durability }

    var keysAreExportable: Bool {
        lock.lock()
        defer { lock.unlock() }
        return calls >= sealedCalls
    }

    /// For the first `calls` lookups custody says its keys cannot be
    /// exported, and hands out custodians that say the same. After that it
    /// is the software custody it wraps again. Stands in for a key store
    /// that turns out not to be what it said.
    func claimNonExportable(forCalls calls: Int) {
        lock.lock()
        sealedCalls = calls
        lock.unlock()
    }

    /// The first `afterCalls` lookups answer; every later one throws `error`.
    func fail(with error: GroupKeyCustodyError, afterCalls: Int) {
        lock.lock()
        failure = (afterCalls, error)
        lock.unlock()
    }

    var custodianCalls: Int {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    func custodian(
        for anchor: GroupAnchor, expecting key: IdentityPublicKeyDescriptor
    ) async throws -> any OrganizationKeyCustodian {
        let (refusal, sealed): (GroupKeyCustodyError?, Bool) = {
            lock.lock()
            defer { lock.unlock() }
            calls += 1
            if let failure, calls > failure.afterCalls { return (failure.error, false) }
            return (nil, calls <= sealedCalls)
        }()
        if let refusal { throw refusal }
        let custodian = try await base.custodian(for: anchor, expecting: key)
        return sealed ? GroupTestSealedCustodian(base: custodian) : custodian
    }

    func provision(for anchor: GroupAnchor) async throws -> GroupProvisionedKeys {
        try await base.provision(for: anchor)
    }

    func discard(for anchor: GroupAnchor) async throws {
        try await base.discard(for: anchor)
    }
}

/// A custodian that says its key cannot be exported. The key is the software
/// key of the custodian it wraps.
struct GroupTestSealedCustodian: OrganizationKeyCustodian {
    let base: any OrganizationKeyCustodian
    let keyIsExportable = false

    func publicKey() async throws -> IdentityPublicKeyDescriptor { try await base.publicKey() }
    func sign(_ data: Data) async throws -> Data { try await base.sign(data) }
    func signingIdentity() async throws -> Identity { try await base.signingIdentity() }
}

/// Stands between a test resolver and the in-memory storage, and can do the
/// one thing that storage cannot: take a write, report success and keep
/// nothing, as a disk that lost it would.
final class GroupTestStorageFront: CellStorage, @unchecked Sendable {
    let inner: InMemoryCellStorage
    private let lock = NSLock()
    private var dropping = false
    private var dropped = 0

    init(_ inner: InMemoryCellStorage) {
        self.inner = inner
    }

    var dropWrites: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return dropping
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            dropping = newValue
        }
    }

    /// Writes that were reported as taken and were not kept.
    var droppedWrites: Int {
        lock.lock()
        defer { lock.unlock() }
        return dropped
    }

    private var droppingFor: Set<String> = []
    private var failingLoadsFor: Set<String> = []

    /// Fails the writes of one cell, as a full disk, and lets the others
    /// through.
    func failWrites(for uuid: String, _ drop: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if drop { droppingFor.insert(uuid) } else { droppingFor.remove(uuid) }
    }

    /// Makes the file of one cell unreadable. Its writes still land.
    func failLoads(for uuid: String, _ fail: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if fail { failingLoadsFor.insert(uuid) } else { failingLoadsFor.remove(uuid) }
    }

    private func drops(_ uuid: String) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if droppingFor.contains(uuid) {
            throw CocoaError(.fileWriteOutOfSpace)
        }
        if dropping { dropped += 1 }
        return dropping
    }

    private func failsLoad(_ reference: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return failingLoadsFor.contains { reference.contains($0) }
    }

    func loadEmitCell(with uuid: String, decoder: CellJSONCoder) throws -> Emit {
        if failsLoad(uuid) { throw CocoaError(.fileReadCorruptFile) }
        return try inner.loadEmitCell(with: uuid, decoder: decoder)
    }

    func loadEmitCell(at path: String, decoder: CellJSONCoder) throws -> Emit {
        if failsLoad(path) { throw CocoaError(.fileReadCorruptFile) }
        return try inner.loadEmitCell(at: path, decoder: decoder)
    }

    func storeCell(cellName: String, cell: Codable, uuid: String) throws {
        if try drops(uuid) { return }
        try inner.storeCell(cellName: cellName, cell: cell, uuid: uuid)
    }

    func storeCell(cellName: String, cell: Codable, uuid: String, options: CellStorageWriteOptions) throws {
        if try drops(uuid) { return }
        try inner.storeCell(cellName: cellName, cell: cell, uuid: uuid, options: options)
    }
}

/// Where a test node keeps its ledger between restarts. Compare and swap, as
/// the book asks of a store.
final class GroupTestLedgerShelf: @unchecked Sendable {
    private let lock = NSLock()
    private var held: GroupLedger?
    private var failing = false
    private var holdingSignatures = false
    private var waitingSigners = 0

    /// While true, a signature the node ledger asks of the node owner is
    /// not given: the write that needs it waits, in short sleeps. Lets a
    /// test stand inside a stop or a resume, after the vault cell has taken
    /// its gate and before the ledger holds the record.
    var holdSignatures: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return holdingSignatures
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            holdingSignatures = newValue
        }
    }

    /// Ledger signatures that are being held back right now.
    var waitingSignatures: Int {
        lock.lock()
        defer { lock.unlock() }
        return waitingSigners
    }

    private func addWaiting(_ change: Int) {
        lock.lock()
        waitingSigners += change
        lock.unlock()
    }

    func waitWhileSignaturesAreHeld() async throws {
        guard holdSignatures else { return }
        addWaiting(1)
        defer { addWaiting(-1) }
        while holdSignatures {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    var ledger: GroupLedger? {
        lock.lock()
        defer { lock.unlock() }
        return held
    }

    /// From here on the shelf takes nothing.
    var failWrites: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return failing
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            failing = newValue
        }
    }

    func place(_ ledger: GroupLedger) {
        lock.lock()
        defer { lock.unlock() }
        held = ledger
    }

    func store(_ ledger: GroupLedger, replacing: GroupLedgerHead) throws {
        lock.lock()
        defer { lock.unlock() }
        if failing { throw GroupEntityTestFailure(what: "the ledger shelf takes nothing") }
        guard held?.head == replacing else { throw GroupLedgerError.headMoved }
        held = ledger
    }
}

/// Keeps what a feed sends.
final class GroupTestFlowCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var collected: [FlowElement] = []
    var cancellable: AnyCancellable?

    func append(_ element: FlowElement) {
        lock.lock()
        collected.append(element)
        lock.unlock()
    }

    var elements: [FlowElement] {
        lock.lock()
        defer { lock.unlock() }
        return collected
    }
}

enum GroupTestOperatorError: Error, Equatable {
    /// The vault cell did not sign the operator contract for this identity.
    case agreementRejected
    /// The cell answered, and the vault is not in the state asked for.
    case notStopped
    case stillStopped
}

/// XCTest has no async form of XCTAssertThrowsError.
func XCTAssertThrowsErrorAsync<T>(
    _ expression: @autoclosure () async throws -> T,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ handler: (Error) -> Void
) async {
    do {
        _ = try await expression()
        XCTFail("no error was thrown", file: file, line: line)
    } catch {
        handler(error)
    }
}

class GroupVaultCellTestCase: GroupEntityPureTestCase {
    typealias Field = OrganizationVaultCell.StateField
    typealias Action = OrganizationVaultCell.ActionField
    typealias Operate = OrganizationVaultCell.OperateField

    /// The identity vault every host of the test is built on.
    var vault: GroupTestIdentityVault!
    /// The rig from `CellBaseTestSupport`: storage, clock and node owner of
    /// the test's node, and the resolver and host of its current process.
    var node: IsolatedGroupTestNode!
    var clock: GroupTestClock! { node?.clock }
    var storage: InMemoryCellStorage! {
        get { node?.storage }
        set { node.storage = newValue }
    }
    /// What the current process's resolver writes through.
    var front: GroupTestStorageFront!
    var shelf: GroupTestLedgerShelf!
    var resolver: CellResolver!
    var host: GroupEntityHost!
    /// The node ledger the current host writes to, when it has one.
    var book: GroupLedgerBook?
    var custody: GroupTestCustody!
    var nodeOwner: Identity!
    /// The vault cell of the fixture group, as the node ledger would record it.
    var vaultUUID: String?
    /// Whether the node has recorded that the fixture group was created, as
    /// the node ledger's `active` would say. `createGroup` sets it, and a
    /// restart passes it on to the host.
    var genesisRecorded = false
    var heartbeat: TimeInterval = GroupEntityHost.heartbeatInterval
    /// Applied to the custody of the next process.
    var custodyFailure: (error: GroupKeyCustodyError, afterCalls: Int)?
    /// Applied to the custody of the next process: see
    /// `GroupTestCustody.claimNonExportable(forCalls:)`.
    var custodySealedCalls = 0
    /// Applied to the custody of the next process: false makes its key
    /// store ephemeral.
    var custodyDurable = true
    /// Owners whose mark or links in the process-wide link registry the test
    /// leaves behind.
    var linkedOwnerUUIDs: [String] = []

    private var previousVault: IdentityVaultProtocol?
    private var previousResolver: CellResolverProtocol?
    private var previousTypedCellUtility: TypedCellProtocol?
    private var previousMasterKey: Data?

    override func setUp() async throws {
        try await super.setUp()
        previousVault = CellBase.defaultIdentityVault
        previousResolver = CellBase.defaultCellResolver
        previousTypedCellUtility = CellBase.typedCellUtility
        previousMasterKey = CellBase.persistedCellMasterKey
        // Decoys: none of these is the group's.
        CellBase.defaultIdentityVault = EphemeralIdentityVault()
        CellBase.defaultCellResolver = CellResolver.sharedInstance
        CellBase.typedCellUtility = nil
        // Test value only. It encrypts cell bytes held in memory.
        CellBase.persistedCellMasterKey = Data(repeating: 0x5a, count: 32)
        await CredentialStatusRegistry.shared.clear()

        vault = GroupTestIdentityVault(wrapping: identityVault)
        shelf = GroupTestLedgerShelf()
        nodeOwner = try await identity("node-owner")
        node = IsolatedGroupTestNode(
            identityVault: vault,
            nodeOwner: nodeOwner,
            clock: GroupTestClock(FixtureGroup.duringGenesis),
            storage: InMemoryCellStorage())
        heartbeat = GroupEntityHost.heartbeatInterval
        custodyFailure = nil
        custodySealedCalls = 0
        custodyDurable = true
        vaultUUID = nil
        genesisRecorded = false
    }

    override func tearDown() async throws {
        for ownerUUID in linkedOwnerUUIDs {
            await IdentityLinkRegistry.shared.clear(ownerUUID: ownerUUID)
        }
        linkedOwnerUUIDs = []
        await CredentialStatusRegistry.shared.clear()
        host = nil
        resolver = nil
        custody = nil
        node?.removeAnchorDirectory()
        node = nil
        vault = nil
        CellBase.defaultIdentityVault = previousVault
        CellBase.defaultCellResolver = previousResolver
        CellBase.typedCellUtility = previousTypedCellUtility
        CellBase.persistedCellMasterKey = previousMasterKey
        try await super.tearDown()
    }

    /// Every identity of these suites signs through the one test vault.
    override func identity(_ context: String) async throws -> Identity {
        guard let identity = await vault.identity(for: context, makeNewIfNotFound: true) else {
            throw IdentityVaultError.noVaultIdentity
        }
        return identity
    }

    override func makeParties(
        founderNames: [String] = ["kjetil"], anchor: GroupAnchor = FixtureGroup.anchor
    ) async throws -> Parties {
        let parties = try await super.makeParties(founderNames: founderNames, anchor: anchor)
        linkedOwnerUUIDs.append(parties.cellOwner.uuid)
        return parties
    }

    /// Composite values are compared as canonical JSON: sorted keys, no
    /// escaping differences.
    func canonicalJSON<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    // MARK: Processes

    func makeAdapters(custody: any OrganizationKeyCustodyProviding) -> GroupHostAdapters {
        GroupHostAdapters(
            freshAuth: RefusingFreshAuthVerifier(),
            recipients: NoRecipientDirectory(),
            custody: custody,
            nodeAnchor: FileGroupNodeAnchorStore(
                directory: FileManager.default.temporaryDirectory
                    .appendingPathComponent("group-vault-cell-tests-\(UUID().uuidString)", isDirectory: true)),
            ledgerAnchoring: .sameNode(acknowledging: .pinOnSameDisk),
            creation: .closed,
            delivery: HolderFetchOnly()
        )
    }

    /// A resolver that shares nothing in memory with any other, on `storage`.
    func makeResolver(on storage: InMemoryCellStorage) -> CellResolver {
        IsolatedGroupTestNode.makeIsolatedResolver(on: makeFront(storage))
    }

    /// What the next process's resolver writes through: the rig's storage
    /// behind a front this test can make drop or fail.
    func makeFront(_ storage: InMemoryCellStorage) -> CellStorage {
        let front = GroupTestStorageFront(storage)
        self.front = front
        return front
    }

    /// The node ledger as the shelf holds it, opened for writing. An empty
    /// shelf gets an empty ledger the node owner signs.
    func openLedger() async throws -> GroupLedgerBook {
        let nodeKey = try descriptor(nodeOwner)
        let owner = try XCTUnwrap(nodeOwner)
        if shelf.ledger == nil {
            let signature = try await owner.sign(data: try GroupLedger.emptySigningData(nodeKey: nodeKey))
            shelf.place(try GroupLedger.empty(nodeKey: nodeKey, signature: try XCTUnwrap(signature)))
        }
        let shelf = try XCTUnwrap(self.shelf)
        return try GroupLedgerBook(
            opening: try XCTUnwrap(shelf.ledger),
            nodeKey: nodeKey,
            sign: { data in
                try await shelf.waitWhileSignaturesAreHeld()
                guard let signature = try await owner.sign(data: data) else {
                    throw GroupEntityTestFailure(what: "the node owner did not sign")
                }
                return signature
            },
            store: { ledger, replacing in try shelf.store(ledger, replacing: replacing) }
        )
    }

    /// The stop the node ledger holds for `anchor`, as a host reads it at
    /// start.
    func ledgerStop(of anchor: GroupAnchor = FixtureGroup.anchor) throws -> GroupTableStop? {
        guard let ledger = shelf.ledger,
              case .verified(let view) = ledger.read(nodeKey: try descriptor(nodeOwner)),
              let stop = view.group(anchor)?.stop else {
            return nil
        }
        return GroupTableStop(reason: stop.reason, at: stop.at)
    }

    /// A new process: a new resolver on the test's storage and a test host
    /// attached to it, with the node ledger open unless `withLedger` is false.
    @discardableResult
    func boot(withLedger: Bool = true) async throws -> GroupEntityHost {
        let custody = GroupTestCustody(vault: vault, durable: custodyDurable)
        if let custodyFailure {
            custody.fail(with: custodyFailure.error, afterCalls: custodyFailure.afterCalls)
        }
        custody.claimNonExportable(forCalls: custodySealedCalls)
        let made = try await node.restart(
            adapters: makeAdapters(custody: custody),
            heartbeat: heartbeat,
            front: { [unowned self] in self.makeFront($0) }
        )
        let next = try XCTUnwrap(node.resolver)
        book = nil
        if withLedger {
            let opened = try await openLedger()
            made.useLedger(opened)
            book = opened
        }
        self.custody = custody
        resolver = next
        host = made
        return made
    }

    /// A new node with nothing stored: clock, storage, ledger, resolver and
    /// host, and the group's vault cell built and bound.
    func startFresh(
        _ definition: GroupDefinition,
        now: Date = FixtureGroup.duringGenesis,
        storage: InMemoryCellStorage = InMemoryCellStorage(),
        withLedger: Bool = true
    ) async throws -> OrganizationVaultCell {
        clock.now = now
        self.storage = storage
        shelf = GroupTestLedgerShelf()
        try await boot(withLedger: withLedger)
        let registration = try await host.registerVault(definition, plan: .create)
        XCTAssertNil(registration.refusal)
        let cell = try XCTUnwrap(registration.cell)
        vaultUUID = cell.uuid
        genesisRecorded = false
        return cell
    }

    /// A new process on the same stored bytes and the same ledger: the vault
    /// cell is restored by the UUID the node recorded for it.
    func restartVault(
        _ definition: GroupDefinition,
        now: Date = FixtureGroup.duringGenesis,
        withLedger: Bool = true,
        passingLedgerStop: Bool = true,
        configuredStop: GroupTableStop? = nil
    ) async throws -> OrganizationVaultCell {
        clock.now = now
        try await boot(withLedger: withLedger)
        let registration = try await host.registerVault(
            definition, plan: .restore(uuid: try XCTUnwrap(vaultUUID), genesisRecorded: genesisRecorded),
            stop: passingLedgerStop ? try ledgerStop(of: definition.anchor) : nil,
            configuredStop: configuredStop)
        XCTAssertNil(registration.refusal)
        return try XCTUnwrap(registration.cell)
    }

    /// A vault cell nobody registered: the resolve is added by hand, as any
    /// code with the resolver could, and the cell is made by resolving it.
    func unregisteredVaultCell(
        named name: String = FixtureGroup.vaultCellName, owner: Identity, on resolver: CellResolver
    ) async throws -> OrganizationVaultCell {
        try await resolver.addCellResolve(
            name: name,
            cellScope: .scaffoldUnique,
            persistency: .persistant,
            identityDomain: "test:unregistered-vault",
            owner: owner,
            ownerPolicy: .strict,
            type: OrganizationVaultCell.self
        )
        let cell = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: owner)
        return try XCTUnwrap(cell as? OrganizationVaultCell)
    }

    /// The stored vault cell brought back under its name with no group
    /// registered for it: what a process that knows the cell and not the
    /// group would hold.
    func restoreUnregistered(
        uuid: String, named name: String = FixtureGroup.vaultCellName, owner: Identity, on resolver: CellResolver
    ) async throws -> OrganizationVaultCell {
        try await resolver.addCellResolve(
            name: name,
            cellScope: .scaffoldUnique,
            persistency: .persistant,
            identityDomain: "test:unregistered-vault",
            owner: owner,
            ownerPolicy: .strict,
            type: OrganizationVaultCell.self
        )
        let result = await resolver.restorePersistedNamedScaffoldCell(
            uuid: uuid, named: name, as: OrganizationVaultCell.self, requester: owner,
            authorization: CellResolverRecoveryAuthorization())
        guard case .restored(let restored) = result, let cell = restored as? OrganizationVaultCell else {
            throw GroupEntityTestFailure(what: "the stored vault cell was not restored")
        }
        return cell
    }

    /// The fixture group's definition with one thing changed.
    func makeDefinition(
        _ parties: Parties, _ change: (inout GroupDefinition.Draft) throws -> Void
    ) throws -> GroupDefinition {
        var draft = try makeDraft(parties)
        try change(&draft)
        return try GroupDefinition(validating: draft)
    }

    /// A new process in which `definition` is offered for the stored vault
    /// cell and the host refuses to register it.
    func assertRestartThrows(
        _ expected: GroupEntityRefusal,
        _ definition: GroupDefinition,
        now: Date = FixtureGroup.duringGenesis,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        clock.now = now
        try await boot()
        await assertRegistrationThrows(
            expected, definition, plan: .restore(uuid: try XCTUnwrap(vaultUUID), genesisRecorded: genesisRecorded),
            file: file, line: line)
        XCTAssertNil(host.entry(for: definition.anchor), "nothing is registered", file: file, line: line)
        let known = await resolver.resolveOwnerPolicy(named: definition.names.vault)
        XCTAssertNil(known, "the name got no resolve", file: file, line: line)
    }

    /// What a host does after a ledger write whose outcome it does not know:
    /// reads what storage holds and takes it.
    func reopenLedger() async throws {
        try await XCTUnwrap(book).reopen(on: try XCTUnwrap(shelf.ledger))
    }

    func assertRegistrationThrows(
        _ expected: GroupEntityRefusal,
        _ definition: GroupDefinition,
        plan: GroupVaultCellPlan,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await host.registerVault(definition, plan: plan)
            XCTFail("the registration was taken", file: file, line: line)
        } catch let refused as GroupEntityRefused {
            XCTAssertEqual(refused.code, expected, file: file, line: line)
        } catch {
            XCTFail("unexpected error \(error)", file: file, line: line)
        }
    }

    // MARK: Vault cell

    /// The vault cell's `state`, read as `requester`.
    func vaultState(_ cell: OrganizationVaultCell, as requester: Identity) async throws -> Object {
        let value = try await cell.get(keypath: OrganizationVaultCellContract.state, requester: requester)
        guard case .object(let object) = value else {
            XCTFail("state is not an object: \(value)")
            return [:]
        }
        return object
    }

    /// The definition's seal, signed by `founders` with their own keys, as
    /// the JSON bytes `genesis` takes.
    func sealJSON(_ definition: GroupDefinition, signedBy founders: [Identity]) async throws -> Data {
        var seal = try definition.unsignedSeal()
        for founder in founders {
            try await seal.sign(as: founder, now: clock.now)
        }
        return try JSONEncoder().encode(seal)
    }

    func genesisPayload(_ sealJSON: Data) -> ValueType {
        .object([OrganizationVaultCell.sealJSONField: .data(sealJSON)])
    }

    /// Creates the group in `cell` as the cell owner: every founder signs the
    /// seal the definition derives, and the vault cell takes it.
    @discardableResult
    func createGroup(
        in cell: OrganizationVaultCell,
        definition: GroupDefinition,
        parties: Parties
    ) async throws -> Object {
        let seal = try await sealJSON(definition, signedBy: parties.founders)
        let result = try await cell.set(
            keypath: OrganizationVaultCellContract.genesis,
            value: genesisPayload(seal),
            requester: parties.cellOwner
        )
        guard case .object(let object)? = result else {
            XCTFail("genesis did not return the state: \(String(describing: result))")
            return [:]
        }
        genesisRecorded = true
        return object
    }

    func assertGenesisRefused(
        _ cell: OrganizationVaultCell,
        _ payload: ValueType,
        as requester: Identity,
        _ expected: OrganizationVaultCellError,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await cell.set(keypath: OrganizationVaultCellContract.genesis, value: payload, requester: requester)
            XCTFail("genesis was accepted", file: file, line: line)
        } catch let error as OrganizationVaultCellError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            XCTFail("unexpected error \(error)", file: file, line: line)
        }
    }

    /// All a reader gets from a refused or store-failed vault on these
    /// suites' host: the four fields, and the mark of a test host.
    static let refusedFields = OrganizationVaultCell.StateField.refusedFields.union([Field.testHost])
    static let operateStateFields = OrganizationVaultCell.OperateField.stateFields.union([Operate.testHost])

    func assertRefused(
        _ state: Object,
        _ code: GroupEntityRefusal,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(state[Field.phase], .string("refused"), file: file, line: line)
        XCTAssertEqual(state[Field.refusal], .string(code.rawValue), file: file, line: line)
        XCTAssertEqual(Set(state.keys), Self.refusedFields, "a refused state carries four fields", file: file, line: line)
        XCTAssertEqual(state[Field.testHost], .bool(true), file: file, line: line)
    }

    func assertPhase(
        _ cell: OrganizationVaultCell,
        _ expected: OrganizationVaultCell.Phase,
        _ what: String = "",
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let phase = await cell.currentPhase()
        XCTAssertEqual(phase, expected, what, file: file, line: line)
    }

    /// The vault cell as storage holds it now: a detached instance decoded
    /// from the stored bytes, never started.
    func storedVaultCell(uuid: String) async throws -> OrganizationVaultCell {
        try resolver.registerPersistedCellType(OrganizationVaultCell.self)
        guard case .loaded(let cell) = await resolver.loadTypedEmitCellResultFromOwnStorage(with: uuid) else {
            throw GroupEntityTestFailure(what: "storage holds no readable cell \(uuid)")
        }
        return try XCTUnwrap(cell as? OrganizationVaultCell)
    }

    func storedSnapshotData(uuid: String) async throws -> Data? {
        try await storedVaultCell(uuid: uuid).persistedSnapshotData
    }

    /// Places a cell file in storage the way someone with the disk would:
    /// not through the cell and not through the resolver. The running cell
    /// is not told.
    func placeInStorage(_ cell: OrganizationVaultCell) throws {
        try storage.storeCell(
            cellName: String(describing: OrganizationVaultCell.self), cell: cell, uuid: cell.uuid)
    }

    /// Does what someone with the disk can do: replaces the snapshot bytes in
    /// the stored cell file and leaves everything else as it was. No key of
    /// the cell can do this.
    func rewriteStoredSnapshot(
        of cell: OrganizationVaultCell,
        _ transform: (Data?) throws -> Data?
    ) async throws {
        let encoded = try JSONEncoder().encode(cell)
        var object = try XCTUnwrap(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let current = (object["snapshotData"] as? String).flatMap { Data(base64Encoded: $0) }
        XCTAssertEqual(current, cell.persistedSnapshotData, "the cell file carries the snapshot as raw bytes")
        let next = try transform(current)
        if let next {
            object["snapshotData"] = next.base64EncodedString()
        } else {
            object.removeValue(forKey: "snapshotData")
        }
        let rewritten = try JSONDecoder().decode(
            OrganizationVaultCell.self,
            from: try JSONSerialization.data(withJSONObject: object)
        )
        XCTAssertEqual(rewritten.uuid, cell.uuid)
        try placeInStorage(rewritten)
        let stored = try await storedSnapshotData(uuid: cell.uuid)
        XCTAssertEqual(stored, next)
    }

    /// As `rewriteStoredSnapshot`, for any field of the cell file and any JSON
    /// value, so a field can be given a value its type cannot hold. With nil
    /// the field is taken out.
    func rewriteStoredField(of cell: OrganizationVaultCell, _ key: String, to value: Any?) async throws {
        let rewritten = try JSONDecoder().decode(
            OrganizationVaultCell.self,
            from: try vaultCellJSON(cell, replacing: key, with: value)
        )
        XCTAssertEqual(rewritten.uuid, cell.uuid)
        try placeInStorage(rewritten)
    }

    /// The cell as the JSON document its file holds, with one field replaced
    /// or, with nil, removed.
    func vaultCellJSON(_ cell: OrganizationVaultCell, replacing key: String, with value: Any?) throws -> Data {
        let encoded = try JSONEncoder().encode(cell)
        var object = try XCTUnwrap(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        if let value {
            object[key] = value
        } else {
            object.removeValue(forKey: key)
        }
        return try JSONSerialization.data(withJSONObject: object)
    }

    /// One field of the vault cell's file as storage holds it now, as JSON
    /// text inside a one-element list. Nil when the file has no such field.
    func storedVaultCellField(uuid: String, _ key: String) async throws -> String? {
        let encoded = try JSONEncoder().encode(try await storedVaultCell(uuid: uuid))
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        guard let value = object[key] else { return nil }
        return try jsonText(value)
    }

    func jsonText(_ value: Any) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: [value], options: [.sortedKeys]), as: UTF8.self)
    }

    /// Decodes a stored snapshot, changes it and encodes it again.
    func changedSnapshot(
        _ data: Data?,
        _ change: (inout OrganizationVaultSnapshot) throws -> Void
    ) throws -> Data {
        var snapshot = try JSONDecoder().decode(OrganizationVaultSnapshot.self, from: try XCTUnwrap(data))
        try change(&snapshot)
        return try JSONEncoder().encode(snapshot)
    }

    // MARK: Proposals and approvals

    /// A public descriptor as the JSON bytes `propose` takes.
    func descriptorData(_ identity: Identity) throws -> Data {
        try JSONEncoder().encode(try descriptor(identity))
    }

    struct Proposed {
        var proposal: OrganizationActionProposal
        var proposalJSON: Data
        var payloadJSON: Data
        var summary: String
    }

    /// Calls `propose` as `owner` (the cell owner) and decodes the answer.
    func propose(_ payload: Object, in cell: OrganizationVaultCell, as owner: Identity) async throws -> Proposed {
        let result = try await cell.set(
            keypath: OrganizationVaultCellContract.propose,
            value: .object(payload),
            requester: owner
        )
        guard case .object(let object)? = result,
              case .data(let proposalJSON)? = object[Action.proposalJSON],
              case .data(let payloadJSON)? = object[Action.payloadJSON],
              case .string(let summary)? = object[Action.summary] else {
            throw GroupEntityTestFailure(what: "propose did not return proposal, payload and summary: \(String(describing: result))")
        }
        XCTAssertEqual(object.count, 3)
        return Proposed(
            proposal: try JSONDecoder().decode(OrganizationActionProposal.self, from: proposalJSON),
            proposalJSON: proposalJSON,
            payloadJSON: payloadJSON,
            summary: summary
        )
    }

    func rolePayload(
        subject: Identity,
        proposer: Identity,
        role: String = TestRole.student,
        cohort: String? = "2026",
        validUntil: String = "2027-06-30T00:00:00Z"
    ) throws -> Object {
        var payload: Object = [
            Action.kind: .string(OrganizationActionClass.roleIssue),
            Action.proposer: .data(try descriptorData(proposer)),
            Action.subject: .data(try descriptorData(subject)),
            Action.role: .string(role),
            Action.validUntil: .string(validUntil),
        ]
        if let cohort {
            payload[Action.cohort] = .string(cohort)
        }
        return payload
    }

    func revocationPayload(credentialIDs: [String], proposer: Identity) throws -> Object {
        [
            Action.kind: .string(OrganizationActionClass.roleRevoke),
            Action.proposer: .data(try descriptorData(proposer)),
            Action.credentialIDs: .list(credentialIDs.map(ValueType.string)),
        ]
    }

    func amendmentPayload(next: GovernancePolicy, proposer: Identity) throws -> Object {
        [
            Action.kind: .string(OrganizationActionClass.policyAmend),
            Action.proposer: .data(try descriptorData(proposer)),
            Action.policyJSON: .data(try JSONEncoder().encode(next)),
        ]
    }

    /// The proposal with one approval from each of `approvers`, each signed
    /// with the approver's own key, as the JSON bytes `sign` takes.
    func bundleJSON(
        _ proposal: OrganizationActionProposal,
        approvedBy approvers: [Identity],
        decision: OrganizationApprovalDecision = .approve
    ) async throws -> Data {
        var approvals: [OrganizationApproval] = []
        for approver in approvers {
            approvals.append(try await OrganizationApproval.signed(
                proposal: proposal,
                approver: approver,
                role: TestRole.owner,
                decision: decision,
                now: clock.now
            ))
        }
        return try JSONEncoder().encode(ApprovalBundle(proposal: proposal, approvals: approvals))
    }

    func signPayload(bundleJSON: Data, payloadJSON: Data) -> ValueType {
        .object([Action.bundleJSON: .data(bundleJSON), Action.payloadJSON: .data(payloadJSON)])
    }

    struct Signed {
        var resultJSON: Data
        var journalSequence: Int
    }

    /// Calls `sign` as `owner` (the cell owner) and decodes the answer.
    func sign(
        bundleJSON: Data,
        payloadJSON: Data,
        in cell: OrganizationVaultCell,
        as owner: Identity
    ) async throws -> Signed {
        let result = try await cell.set(
            keypath: OrganizationVaultCellContract.sign,
            value: signPayload(bundleJSON: bundleJSON, payloadJSON: payloadJSON),
            requester: owner
        )
        guard case .object(let object)? = result,
              case .data(let resultJSON)? = object[Action.resultJSON],
              case .integer(let journalSequence)? = object[Action.journalSequence] else {
            throw GroupEntityTestFailure(what: "sign did not return a result and a journal sequence: \(String(describing: result))")
        }
        XCTAssertEqual(object.count, 2)
        return Signed(resultJSON: resultJSON, journalSequence: journalSequence)
    }

    /// Proposes a role for `subject`, has `approvers` approve it and has the
    /// vault sign it. Returns the signed credential.
    @discardableResult
    func issueRole(
        to subject: Identity,
        approvedBy approvers: [Identity],
        in cell: OrganizationVaultCell,
        as owner: Identity
    ) async throws -> VCClaim {
        let proposer = try XCTUnwrap(approvers.first)
        let proposed = try await propose(try rolePayload(subject: subject, proposer: proposer), in: cell, as: owner)
        let bundle = try await bundleJSON(proposed.proposal, approvedBy: approvers)
        let signed = try await sign(bundleJSON: bundle, payloadJSON: proposed.payloadJSON, in: cell, as: owner)
        return try JSONDecoder().decode(VCClaim.self, from: signed.resultJSON)
    }

    /// The vault cell's `ledger`, read as `requester`.
    func vaultLedger(_ cell: OrganizationVaultCell, as requester: Identity) async throws -> Object {
        let value = try await cell.get(keypath: OrganizationVaultCellContract.ledger, requester: requester)
        guard case .object(let object) = value else {
            throw GroupEntityTestFailure(what: "ledger is not an object: \(value)")
        }
        return object
    }

    /// The snapshot storage holds for `cell` now.
    func storedSnapshot(of cell: OrganizationVaultCell) async throws -> OrganizationVaultSnapshot {
        let data = try await storedSnapshotData(uuid: cell.uuid)
        return try JSONDecoder().decode(OrganizationVaultSnapshot.self, from: try XCTUnwrap(data))
    }

    // MARK: Operator

    static let operateGrants: [(keypath: String, permission: String)] = [
        (OrganizationVaultCellContract.operateState, "r---"),
        (OrganizationVaultCellContract.operateStop, "-w--"),
        (OrganizationVaultCellContract.operateResume, "-w--"),
    ]

    /// A request for a contract on the vault cell with exactly `grants`.
    func operatorRequest(for cell: OrganizationVaultCell, grants: [(keypath: String, permission: String)]) -> Agreement {
        let request = Agreement(owner: cell.storedOwnerIdentity)
        request.name = "Organization vault operator"
        request.grants = grants.map { Grant(keypath: $0.keypath, permission: $0.permission) }
        request.conditions = [OrganizationVaultCell.operatorCondition]
        request.duration = 60 * 60
        return request
    }

    func operateState(_ cell: OrganizationVaultCell, as requester: Identity) async throws -> Object {
        let value = try await cell.get(keypath: OrganizationVaultCellContract.operateState, requester: requester)
        guard case .object(let object) = value else {
            throw GroupEntityTestFailure(what: "operate.state is not an object: \(value)")
        }
        return object
    }

    func stopPayload(_ reason: String) -> ValueType {
        .object([Operate.reason: .string(reason)])
    }

    /// The stop the way a host asks for it: the operator Agreement, which
    /// the cell signs only for the node owner, and `operate.stop` under it.
    @discardableResult
    func requestStop(
        on cell: OrganizationVaultCell, as operatorIdentity: Identity, reason: String
    ) async throws -> Object {
        let request = operatorRequest(for: cell, grants: Self.operateGrants)
        request.signatories = [operatorIdentity]
        guard await cell.addAgreement(request, for: operatorIdentity) == .signed else {
            throw GroupTestOperatorError.agreementRejected
        }
        let answer = try await cell.set(
            keypath: OrganizationVaultCellContract.operateStop,
            value: stopPayload(reason),
            requester: operatorIdentity
        )
        guard case .object(let state)? = answer, state[Operate.stopped] == .bool(true) else {
            throw GroupTestOperatorError.notStopped
        }
        return state
    }

    @discardableResult
    func requestResume(on cell: OrganizationVaultCell, as operatorIdentity: Identity) async throws -> Object {
        let request = operatorRequest(for: cell, grants: Self.operateGrants)
        request.signatories = [operatorIdentity]
        guard await cell.addAgreement(request, for: operatorIdentity) == .signed else {
            throw GroupTestOperatorError.agreementRejected
        }
        let answer = try await cell.set(
            keypath: OrganizationVaultCellContract.operateResume,
            value: .object([:]),
            requester: operatorIdentity
        )
        guard case .object(let state)? = answer, state[Operate.stopped] == .bool(false) else {
            throw GroupTestOperatorError.stillStopped
        }
        return state
    }

    // MARK: Assertions

    func assertDenied(
        _ what: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () async throws -> Any?
    ) async {
        do {
            let value = try await body()
            if let value = value as? ValueType, value == .string("denied") {
                return
            }
            XCTFail("\(what) was answered: \(String(describing: value))", file: file, line: line)
        } catch CellAuthorizationError.denied(let decision) {
            XCTAssertFalse(decision.allowed, file: file, line: line)
        } catch {
            XCTFail("\(what) failed with \(error), not a denial", file: file, line: line)
        }
    }

    func assertVaultError(
        _ expected: OrganizationVaultCellError,
        _ what: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () async throws -> Any?
    ) async {
        do {
            let value = try await body()
            XCTFail("\(what) was accepted: \(String(describing: value))", file: file, line: line)
        } catch let error as OrganizationVaultCellError {
            XCTAssertEqual(error, expected, what, file: file, line: line)
        } catch {
            XCTFail("\(what) failed with \(error)", file: file, line: line)
        }
    }

    func assertVaultRefuses(
        _ expected: OrganizationVaultError,
        _ what: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () async throws -> Any?
    ) async {
        do {
            let value = try await body()
            XCTFail("\(what) was accepted: \(String(describing: value))", file: file, line: line)
        } catch let error as OrganizationVaultError {
            XCTAssertEqual(error, expected, what, file: file, line: line)
        } catch {
            XCTFail("\(what) failed with \(error)", file: file, line: line)
        }
    }
}
