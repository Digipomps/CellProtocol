// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
@testable import CellBase

/// What a store did, in order, as its write steps report it.
private final class StepLog: @unchecked Sendable {
    private let lock = NSLock()
    private var steps: [String] = []

    func add(_ step: String) {
        lock.lock()
        defer { lock.unlock() }
        steps.append(step)
    }

    var all: [String] {
        lock.lock()
        defer { lock.unlock() }
        return steps
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set() {
        lock.lock()
        defer { lock.unlock() }
        value = true
    }

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

/// The node anchor file: what a node remembers outside cell storage. It only
/// moves forward, and a store that cannot be read is never "nothing stored".
final class GroupNodeAnchorStoreTests: XCTestCase {
    private var directory: URL!
    private let node = GroupLedgerTestNode("anchor-store-node", uuid: "node-1")
    private let otherNode = GroupLedgerTestNode("anchor-store-other-node", uuid: "node-2")
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private var vault: EphemeralIdentityVault!
    private var custodian: SoftwareOrganizationKeyCustodian!
    private var issuerDID: String!

    override func setUp() async throws {
        try await super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("group-node-anchor-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        vault = EphemeralIdentityVault()
        guard let identity = await vault.identity(for: "status-issuer", makeNewIfNotFound: true) else {
            throw IdentityVaultError.noVaultIdentity
        }
        custodian = SoftwareOrganizationKeyCustodian(identity: identity)
        issuerDID = try IdentityLinkProtocolService.did(for: try await custodian.publicKey())
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
        try await super.tearDown()
    }

    // MARK: Helpers

    private func store() -> FileGroupNodeAnchorStore {
        FileGroupNodeAnchorStore(directory: directory)
    }

    private var fileURL: URL { store().fileURL }

    private func head(_ sequence: UInt64, fill: UInt8 = 1, signer: GroupLedgerTestNode? = nil) throws -> GroupLedgerHead {
        try GroupLedgerForge.head(
            sequence: sequence, headHash: Data(repeating: fill, count: 32), signer: signer ?? node)
    }

    private func mark(_ sequence: Int, fill: UInt8? = 5) -> CredentialStatusHighWaterMark {
        CredentialStatusHighWaterMark(sequence: sequence, payloadHash: fill.map { Data(repeating: $0, count: 32) })
    }

    private struct Issuer {
        var custodian: SoftwareOrganizationKeyCustodian
        var did: String
    }

    private func otherIssuer() async throws -> Issuer {
        guard let identity = await vault.identity(for: "other-status-issuer", makeNewIfNotFound: true) else {
            throw IdentityVaultError.noVaultIdentity
        }
        let custodian = SoftwareOrganizationKeyCustodian(identity: identity)
        return Issuer(custodian: custodian, did: try IdentityLinkProtocolService.did(for: try await custodian.publicKey()))
    }

    private func list(
        _ sequence: Int, revoked: [String] = [], from issuer: Issuer? = nil
    ) async throws -> OrganizationRoleStatusList {
        let issuer = issuer ?? Issuer(custodian: custodian, did: issuerDID)
        var list = OrganizationRoleStatusList(
            organizationAnchorID: "entity:anchor-store", issuerDID: issuer.did, sequence: sequence,
            issuedAt: IdentityLinkProtocolService.iso8601(t0), revokedCredentialIDs: revoked)
        list.signature = try await issuer.custodian.sign(try list.canonicalPayloadData())
        return list
    }

    private func assertStoreError(
        _ expected: GroupNodeAnchorStoreError, file: StaticString = #filePath, line: UInt = #line,
        _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            XCTFail("stored, expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? GroupNodeAnchorStoreError, expected, file: file, line: line)
        }
    }

    /// Stores `first`, then offers `next` and expects it refused with the
    /// stored anchor left as it was.
    private func assertRefusedAfter(
        _ first: GroupNodeAnchor, _ next: GroupNodeAnchor, _ expected: GroupNodeAnchorStoreError,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        try? FileManager.default.removeItem(at: fileURL)
        try await store().store(first)
        let bytes = try Data(contentsOf: fileURL)
        await assertStoreError(expected, file: file, line: line) {
            try await self.store().store(next)
        }
        XCTAssertEqual(try Data(contentsOf: fileURL), bytes, file: file, line: line)
        let held = await store().load()
        XCTAssertEqual(held, .found(first), file: file, line: line)
    }

    // MARK: Reading

    func testAnEmptyDirectoryHoldsNoAnchor() async {
        let found = await store().load()
        XCTAssertEqual(found, GroupNodeAnchorLookup.none)
    }

    func testAMissingDirectoryIsUnavailableAndIsNotMade() async throws {
        let missing = directory.appendingPathComponent("not-mounted", isDirectory: true)
        let store = FileGroupNodeAnchorStore(directory: missing)
        let found = await store.load()
        XCTAssertEqual(found, .unavailable)
        await assertStoreError(.unavailable) {
            try await store.store(GroupNodeAnchor(directoryCellUUID: "cell-1"))
        }
        XCTAssertThrowsError(try store.storeStatusHighWaterMarks([issuerDID: mark(1)])) { error in
            XCTAssertEqual(error as? GroupNodeAnchorStoreError, .unavailable)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))

        // A file where the directory should be is not a directory either.
        let file = directory.appendingPathComponent("a-file")
        try Data("x".utf8).write(to: file)
        let onFile = await FileGroupNodeAnchorStore(directory: file).load()
        XCTAssertEqual(onFile, .unavailable)
    }

    func testWhatIsStoredIsReadBackByANewStore() async throws {
        let anchor = GroupNodeAnchor(
            directoryCellUUID: "D0E5B6B0-0000-4000-8000-000000000001", head: try head(3),
            statusHighWaterMarks: [issuerDID: mark(4), "did:key:other": mark(1, fill: nil)])
        try await store().store(anchor)
        // A restart: nothing is shared with the store that wrote.
        let found = await store().load()
        XCTAssertEqual(found, .found(anchor))
        XCTAssertEqual(fileURL.lastPathComponent, "group-node-anchor.json")
        // Nothing but the anchor file is left in the directory.
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["group-node-anchor.json"])
    }

    func testAFileThatCannotBeReadIsUnavailableAndIsNotOverwritten() async throws {
        let written = try await encodedFile(GroupNodeAnchor(directoryCellUUID: "cell-1"))
        let valid = try JSONSerialization.jsonObject(with: written) as! [String: Any]
        var newer = valid
        newer["version"] = 2
        var noVersion = valid
        noVersion["version"] = nil
        var emptyCell = valid
        emptyCell["directoryCellUUID"] = ""
        var spacedCell = valid
        spacedCell["directoryCellUUID"] = "cell 1"
        var negativeMark = valid
        negativeMark["statusHighWaterMarks"] = ["did:key:a": ["sequence": -1]]
        var shortHash = valid
        shortHash["statusHighWaterMarks"] = ["did:key:a": ["sequence": 1, "payloadHash": Data([1, 2]).base64EncodedString()]]
        var emptyIssuer = valid
        emptyIssuer["statusHighWaterMarks"] = ["": ["sequence": 1]]

        var contents: [(String, Data)] = [
            ("empty", Data()),
            ("not json", Data("not json".utf8)),
            ("truncated", Data(written.dropLast(4))),
            ("a list", Data("[]".utf8)),
            ("too large", Data(repeating: 0x20, count: FileGroupNodeAnchorStore.maximumFileBytes + 1)),
        ]
        for (name, object) in [
            ("newer version", newer), ("no version", noVersion), ("empty cell", emptyCell),
            ("cell with a space", spacedCell), ("negative mark", negativeMark), ("short hash", shortHash),
            ("empty issuer", emptyIssuer),
        ] {
            contents.append((name, try JSONSerialization.data(withJSONObject: object)))
        }
        for (name, bytes) in contents {
            try bytes.write(to: fileURL)
            let found = await store().load()
            XCTAssertEqual(found, .unavailable, name)
            await assertStoreError(.unavailable) {
                try await self.store().store(GroupNodeAnchor(directoryCellUUID: "cell-1"))
            }
            XCTAssertThrowsError(try store().storeStatusHighWaterMarks([issuerDID: mark(1)]), name) { error in
                XCTAssertEqual(error as? GroupNodeAnchorStoreError, .unavailable, name)
            }
            XCTAssertEqual(try Data(contentsOf: fileURL), bytes, name)
        }
    }

    func testADirectoryAtTheFileNameIsUnavailable() async throws {
        try FileManager.default.createDirectory(at: fileURL, withIntermediateDirectories: false)
        let found = await store().load()
        XCTAssertEqual(found, .unavailable)
        await assertStoreError(.unavailable) {
            try await self.store().store(GroupNodeAnchor(directoryCellUUID: "cell-1"))
        }
    }

    func testAStoredHeadWhoseSignatureDoesNotHoldIsUnavailable() async throws {
        try await store().store(GroupNodeAnchor(directoryCellUUID: "cell-1", head: try head(3)))
        var object = try JSONSerialization.jsonObject(with: try Data(contentsOf: fileURL)) as! [String: Any]
        var stored = object["head"] as! [String: Any]
        stored["sequence"] = 9
        object["head"] = stored
        try JSONSerialization.data(withJSONObject: object).write(to: fileURL)
        let found = await store().load()
        XCTAssertEqual(found, .unavailable)
    }

    /// The bytes the store writes for `anchor`, from a directory of its own.
    private func encodedFile(_ anchor: GroupNodeAnchor) async throws -> Data {
        let scratch = directory.appendingPathComponent("scratch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let store = FileGroupNodeAnchorStore(directory: scratch)
        try await store.store(anchor)
        return try Data(contentsOf: store.fileURL)
    }

    // MARK: Forward only

    func testAnAnchorThatIsNotWellFormedIsNotStored() async throws {
        let forged = GroupLedgerHead(
            sequence: 3, headHash: Data(repeating: 1, count: 32), nodeKey: node.descriptor,
            signature: otherNode.sign(try GroupLedgerHead.signingData(
                sequence: 3, headHash: Data(repeating: 1, count: 32), nodeKey: node.descriptor)))
        let shortHead = try GroupLedgerForge.head(sequence: 3, headHash: Data([1, 2, 3]), signer: node)
        let tooMany = Dictionary(uniqueKeysWithValues: (0...GroupNodeAnchor.maximumIssuers).map {
            ("did:key:\($0)", CredentialStatusHighWaterMark(sequence: 1))
        })
        let malformed: [GroupNodeAnchor] = [
            GroupNodeAnchor(directoryCellUUID: ""),
            GroupNodeAnchor(directoryCellUUID: "cell\n1"),
            GroupNodeAnchor(directoryCellUUID: String(repeating: "a", count: GroupNodeAnchor.maximumCellUUIDLength + 1)),
            GroupNodeAnchor(head: forged),
            GroupNodeAnchor(head: shortHead),
            GroupNodeAnchor(statusHighWaterMarks: ["": mark(1)]),
            GroupNodeAnchor(statusHighWaterMarks: [issuerDID: mark(-1)]),
            GroupNodeAnchor(statusHighWaterMarks: [issuerDID: CredentialStatusHighWaterMark(sequence: 1, payloadHash: Data([1]))]),
            GroupNodeAnchor(statusHighWaterMarks: [String(repeating: "d", count: GroupNodeAnchor.maximumIssuerDIDBytes + 1): mark(1)]),
            GroupNodeAnchor(statusHighWaterMarks: tooMany),
        ]
        for anchor in malformed {
            XCTAssertFalse(anchor.isWellFormed)
            await assertStoreError(.malformed) {
                try await self.store().store(anchor)
            }
        }
        let found = await store().load()
        XCTAssertEqual(found, GroupNodeAnchorLookup.none)
        XCTAssertThrowsError(try store().storeStatusHighWaterMarks([issuerDID: mark(-1)])) { error in
            XCTAssertEqual(error as? GroupNodeAnchorStoreError, .malformed)
        }
    }

    func testTheDirectoryCellStaysTheOneItWas() async throws {
        // Set once, after an anchor that had none.
        try await store().store(GroupNodeAnchor(statusHighWaterMarks: [issuerDID: mark(1)]))
        try await store().store(GroupNodeAnchor(directoryCellUUID: "cell-1"))
        let found = await store().load()
        XCTAssertEqual(found, .found(GroupNodeAnchor(directoryCellUUID: "cell-1", statusHighWaterMarks: [issuerDID: mark(1)])))

        let first = GroupNodeAnchor(directoryCellUUID: "cell-1", head: try head(1))
        try await assertRefusedAfter(first, GroupNodeAnchor(directoryCellUUID: "cell-2", head: try head(1)), .directoryCellChanged)
        try await assertRefusedAfter(first, GroupNodeAnchor(directoryCellUUID: nil, head: try head(1)), .directoryCellChanged)
    }

    func testTheHeadNeverGoesBack() async throws {
        let first = GroupNodeAnchor(directoryCellUUID: "cell-1", head: try head(5))
        // An older head, no head, another head at the same place, and a
        // newer head under another node key.
        try await assertRefusedAfter(first, GroupNodeAnchor(directoryCellUUID: "cell-1", head: try head(4)), .headRegression)
        try await assertRefusedAfter(first, GroupNodeAnchor(directoryCellUUID: "cell-1", head: try head(0)), .headRegression)
        try await assertRefusedAfter(first, GroupNodeAnchor(directoryCellUUID: "cell-1", head: nil), .headRegression)
        try await assertRefusedAfter(first, GroupNodeAnchor(directoryCellUUID: "cell-1", head: try head(5, fill: 2)), .headConflict)
        try await assertRefusedAfter(
            first, GroupNodeAnchor(directoryCellUUID: "cell-1", head: try head(6, signer: otherNode)), .nodeKeyChanged)
        try await assertRefusedAfter(
            first, GroupNodeAnchor(directoryCellUUID: "cell-1", head: try head(5, signer: otherNode)), .nodeKeyChanged)

        // Forward, and the same head again, are stored.
        try? FileManager.default.removeItem(at: fileURL)
        try await store().store(first)
        try await store().store(first)
        let next = GroupNodeAnchor(directoryCellUUID: "cell-1", head: try head(6, fill: 3))
        try await store().store(next)
        let found = await store().load()
        XCTAssertEqual(found, .found(next))
    }

    func testAHostStoringTheHeadLowersNoStatusMark() async throws {
        try await store().store(GroupNodeAnchor(
            directoryCellUUID: "cell-1", head: try head(1),
            statusHighWaterMarks: [issuerDID: mark(7), "did:key:b": mark(2, fill: nil)]))
        // The host read the anchor before the marks were raised, and now
        // stores a new head with the marks it read then.
        try await store().store(GroupNodeAnchor(
            directoryCellUUID: "cell-1", head: try head(2),
            statusHighWaterMarks: [issuerDID: mark(3, fill: 9), "did:key:b": mark(2, fill: 6), "did:key:c": mark(1)]))
        let found = await store().load()
        XCTAssertEqual(found, .found(GroupNodeAnchor(
            directoryCellUUID: "cell-1", head: try head(2),
            statusHighWaterMarks: [issuerDID: mark(7), "did:key:b": mark(2, fill: 6), "did:key:c": mark(1)])))

        // And with no marks at all.
        try await store().store(GroupNodeAnchor(directoryCellUUID: "cell-1", head: try head(3)))
        guard case .found(let held) = await store().load() else { return XCTFail("no anchor") }
        XCTAssertEqual(held.statusHighWaterMarks[issuerDID], mark(7))
        XCTAssertEqual(held.head, try head(3))
    }

    // MARK: Status marks from the registry

    func testStatusMarksAreStoredBesideTheRestOfTheAnchor() async throws {
        // On a node with no anchor yet.
        try store().storeStatusHighWaterMarks([issuerDID: mark(1)])
        var found = await store().load()
        XCTAssertEqual(found, .found(GroupNodeAnchor(statusHighWaterMarks: [issuerDID: mark(1)])))

        try await store().store(GroupNodeAnchor(directoryCellUUID: "cell-1", head: try head(4)))
        try store().storeStatusHighWaterMarks([issuerDID: mark(2), "did:key:b": mark(1)])
        found = await store().load()
        XCTAssertEqual(found, .found(GroupNodeAnchor(
            directoryCellUUID: "cell-1", head: try head(4),
            statusHighWaterMarks: [issuerDID: mark(2), "did:key:b": mark(1)])))
    }

    func testARegistryThatWasNotLoadedFromTheStoreCannotLowerAMark() async throws {
        try store().storeStatusHighWaterMarks([issuerDID: mark(5), "did:key:b": mark(2, fill: nil)])
        let bytes = try Data(contentsOf: fileURL)
        let refused: [([String: CredentialStatusHighWaterMark], GroupNodeAnchorStoreError)] = [
            // Below the stored mark.
            ([issuerDID: mark(4), "did:key:b": mark(2)], .statusMarkRegression),
            // One issuer below its mark refuses all that came with it.
            ([issuerDID: mark(4), "did:key:c": mark(1)], .statusMarkRegression),
            // Another list at the stored sequence.
            ([issuerDID: mark(5, fill: 8), "did:key:b": mark(2)], .statusMarkConflict),
            ([issuerDID: mark(5, fill: nil), "did:key:b": mark(2)], .statusMarkConflict),
        ]
        for (marks, expected) in refused {
            XCTAssertThrowsError(try store().storeStatusHighWaterMarks(marks)) { error in
                XCTAssertEqual(error as? GroupNodeAnchorStoreError, expected)
            }
            XCTAssertEqual(try Data(contentsOf: fileURL), bytes)
        }
        // No issuer at all changes nothing.
        try store().storeStatusHighWaterMarks([:])
        XCTAssertEqual(try Data(contentsOf: fileURL), bytes)
        // The same marks, a hash for a mark that had none, and higher marks.
        try store().storeStatusHighWaterMarks([issuerDID: mark(5), "did:key:b": mark(2, fill: 3)])
        try store().storeStatusHighWaterMarks([issuerDID: mark(6, fill: 1), "did:key:b": mark(2, fill: 3)])
        var found = await store().load()
        XCTAssertEqual(found, .found(GroupNodeAnchor(
            statusHighWaterMarks: [issuerDID: mark(6, fill: 1), "did:key:b": mark(2, fill: 3)])))
        // An issuer that is not offered keeps its mark.
        try store().storeStatusHighWaterMarks([issuerDID: mark(7)])
        found = await store().load()
        XCTAssertEqual(found, .found(GroupNodeAnchor(
            statusHighWaterMarks: [issuerDID: mark(7), "did:key:b": mark(2, fill: 3)])))
    }

    func testAFullAnchorRefusesOnlyANewIssuer() async throws {
        var full = Dictionary(uniqueKeysWithValues: (1..<GroupNodeAnchor.maximumIssuers).map {
            ("did:key:filler-\($0)", CredentialStatusHighWaterMark(sequence: 1))
        })
        let registry = CredentialStatusRegistry()
        try await GroupStatusHighWaterMarks.bind(registry, to: store())
        let first = try await list(1)
        try await registry.accept(first, now: t0)
        try await store().store(GroupNodeAnchor(statusHighWaterMarks: full))
        guard case .found(let held) = await store().load() else { return XCTFail("no anchor") }
        XCTAssertEqual(held.statusHighWaterMarks.count, GroupNodeAnchor.maximumIssuers)
        let bytes = try Data(contentsOf: fileURL)

        // One more issuer does not fit, and takes no other issuer's place.
        XCTAssertThrowsError(try store().storeStatusHighWaterMarks(["did:key:one-more": mark(1)])) { error in
            XCTAssertEqual(error as? GroupNodeAnchorStoreError, .statusMarksFull)
        }
        XCTAssertEqual(try Data(contentsOf: fileURL), bytes)
        let other = try await otherIssuer()
        do {
            try await registry.accept(try await list(1, from: other), now: t0)
            XCTFail("a list was installed whose mark is not stored")
        } catch {
            XCTAssertEqual(error as? GroupNodeAnchorStoreError, .statusMarksFull)
        }
        let otherHeld = await registry.hasMirror(issuerDID: other.did)
        XCTAssertFalse(otherHeld)

        // An issuer the anchor holds is still raised and served.
        let revoked = try await list(2, revoked: ["urn:credential:a"])
        try await registry.accept(revoked, now: t0)
        let status = await registry.status(issuerDID: issuerDID, credentialID: "urn:credential:a", now: t0)
        XCTAssertEqual(status, .revoked)
        full[issuerDID] = CredentialStatusHighWaterMark(sequence: 2, payloadHash: try revoked.payloadHash())
        let found = await store().load()
        XCTAssertEqual(found, .found(GroupNodeAnchor(statusHighWaterMarks: full)))
    }

    func testARaisedMarkIsOnDiskBeforeTheListIsServed() async throws {
        let registry = CredentialStatusRegistry()
        try await GroupStatusHighWaterMarks.bind(registry, to: store())
        let first = try await list(1)
        try await registry.accept(first, now: t0)

        guard case .found(let held) = await store().load() else { return XCTFail("no anchor") }
        XCTAssertEqual(held.statusHighWaterMarks, [issuerDID: CredentialStatusHighWaterMark(
            sequence: 1, payloadHash: try first.payloadHash())])
        let status = await registry.status(issuerDID: issuerDID, credentialID: "urn:credential:a", now: t0)
        XCTAssertEqual(status, .valid)
    }

    func testAListWhoseMarkCannotBeSavedIsNotServed() async throws {
        let registry = CredentialStatusRegistry()
        try await GroupStatusHighWaterMarks.bind(registry, to: store())
        try await registry.accept(try await list(1), now: t0)

        // The anchor directory goes away under the node.
        try FileManager.default.removeItem(at: directory)
        do {
            try await registry.accept(try await list(2, revoked: ["urn:credential:a"]), now: t0)
            XCTFail("a list was installed whose mark is not stored")
        } catch {
            XCTAssertEqual(error as? GroupNodeAnchorStoreError, .unavailable)
        }
        let marks = await registry.highWaterMarks()
        XCTAssertEqual(marks, [issuerDID: 1])
        let detail = await registry.statusDetail(issuerDID: issuerDID, credentialID: "urn:credential:a", now: t0)
        XCTAssertEqual(detail.sequence, 1)
    }

    func testARolledBackListIsRefusedAfterARestart() async throws {
        let first = try await list(1)
        let revoked = try await list(2, revoked: ["urn:credential:a"])
        let before = CredentialStatusRegistry()
        try await GroupStatusHighWaterMarks.bind(before, to: store())
        try await before.accept(first, now: t0)
        try await before.accept(revoked, now: t0)

        // Restart: a new registry, a new store object, the same directory.
        let after = CredentialStatusRegistry()
        try await GroupStatusHighWaterMarks.bind(after, to: store())
        do {
            try await after.accept(first, now: t0)
            XCTFail("the list from before the revocation was accepted")
        } catch {
            XCTAssertEqual(
                error as? CredentialStatusMirrorError, .sequenceBelowHighWaterMark(mark: 2, offered: 1))
        }
        var status = await after.status(issuerDID: issuerDID, credentialID: "urn:credential:a", now: t0)
        XCTAssertEqual(status, .unknown)
        // Another list signed at the same sequence is not the one the node had.
        do {
            try await after.accept(try await list(2), now: t0)
            XCTFail("another list at the mark was accepted")
        } catch {
            XCTAssertEqual(error as? CredentialStatusMirrorError, .notTheListAtHighWaterMark(sequence: 2))
        }
        // The list the node had is taken back.
        try await after.accept(revoked, now: t0)
        status = await after.status(issuerDID: issuerDID, credentialID: "urn:credential:a", now: t0)
        XCTAssertEqual(status, .revoked)
    }

    func testAStoreThatCannotBeReadRefusesTheBindAndEveryNewList() async throws {
        try Data("not json".utf8).write(to: fileURL)
        let registry = CredentialStatusRegistry()
        do {
            try await GroupStatusHighWaterMarks.bind(registry, to: store())
            XCTFail("bound to a store that cannot be read")
        } catch {
            XCTAssertEqual(error as? GroupEntityRefused, GroupEntityRefused(.ledgerUnavailable))
        }
        // The marks are unknown, so no list is installed on top of them.
        do {
            try await registry.accept(try await list(1), now: t0)
            XCTFail("a list was installed without the stored marks")
        } catch {
            XCTAssertEqual(error as? GroupNodeAnchorStoreError, .unavailable)
        }
        let held = await registry.hasMirror(issuerDID: issuerDID)
        XCTAssertFalse(held)
        XCTAssertEqual(try Data(contentsOf: fileURL), Data("not json".utf8))
    }

    func testARegistryBoundWithoutItsMarksCannotServeBelowThem() async throws {
        // What `bind` prevents by loading: a registry that saves to the
        // store and never read it.
        try store().storeStatusHighWaterMarks([issuerDID: mark(5)])
        let registry = CredentialStatusRegistry()
        let anchorStore = store()
        await registry.setHighWaterMarkSaver { try anchorStore.storeStatusHighWaterMarks($0) }
        do {
            try await registry.accept(try await list(1), now: t0)
            XCTFail("a list below the stored mark was installed")
        } catch {
            XCTAssertEqual(error as? GroupNodeAnchorStoreError, .statusMarkRegression)
        }
        let held = await registry.hasMirror(issuerDID: issuerDID)
        XCTAssertFalse(held)
    }

    // MARK: One anchor per registry

    func testASecondStoreCannotTakeOverABoundRegistry() async throws {
        let second = directory.appendingPathComponent("second", isDirectory: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        let registry = CredentialStatusRegistry()
        try await GroupStatusHighWaterMarks.bind(registry, to: store())
        await assertStoreError(.registryBoundToAnotherStore) {
            try await GroupStatusHighWaterMarks.bind(registry, to: FileGroupNodeAnchorStore(directory: second))
        }
        // A store that cannot be read does not take the registry either,
        // and does not stand in the way of the one it is bound to.
        let missing = directory.appendingPathComponent("not-mounted", isDirectory: true)
        await assertStoreError(.registryBoundToAnotherStore) {
            try await GroupStatusHighWaterMarks.bind(registry, to: FileGroupNodeAnchorStore(directory: missing))
        }

        let first = try await list(1)
        try await registry.accept(first, now: t0)
        guard case .found(let held) = await store().load() else { return XCTFail("no anchor") }
        XCTAssertEqual(held.statusHighWaterMarks, [issuerDID: CredentialStatusHighWaterMark(
            sequence: 1, payloadHash: try first.payloadHash())])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: second.path), [])

        // After a restart the first store alone refuses the rolled back list.
        let revoked = try await list(2, revoked: ["urn:credential:a"])
        try await registry.accept(revoked, now: t0)
        let after = CredentialStatusRegistry()
        try await GroupStatusHighWaterMarks.bind(after, to: store())
        do {
            try await after.accept(first, now: t0)
            XCTFail("the list from before the revocation was accepted")
        } catch {
            XCTAssertEqual(
                error as? CredentialStatusMirrorError, .sequenceBelowHighWaterMark(mark: 2, offered: 1))
        }
    }

    func testARegistryIsBoundAgainToTheSameAnchor() async throws {
        let registry = CredentialStatusRegistry()
        try await GroupStatusHighWaterMarks.bind(registry, to: store())
        try await registry.accept(try await list(1), now: t0)
        // Another store object on the same directory, also by another path.
        try await GroupStatusHighWaterMarks.bind(registry, to: store())
        let link = FileManager.default.temporaryDirectory
            .appendingPathComponent("group-node-anchor-link-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: directory)
        defer { try? FileManager.default.removeItem(at: link) }
        let linked = FileGroupNodeAnchorStore(directory: link)
        XCTAssertEqual(linked.anchorIdentity, store().anchorIdentity)
        XCTAssertFalse(store().anchorIdentity.isEmpty)
        try await GroupStatusHighWaterMarks.bind(registry, to: linked)

        let second = try await list(2)
        try await registry.accept(second, now: t0)
        guard case .found(let held) = await store().load() else { return XCTFail("no anchor") }
        XCTAssertEqual(held.statusHighWaterMarks[issuerDID]?.sequence, 2)
    }

    func testAStoreThatCouldNotBeReadIsBoundAgainOnceItCan() async throws {
        try Data("not json".utf8).write(to: fileURL)
        let registry = CredentialStatusRegistry()
        do {
            try await GroupStatusHighWaterMarks.bind(registry, to: store())
            XCTFail("bound to a store that cannot be read")
        } catch {
            XCTAssertEqual(error as? GroupEntityRefused, GroupEntityRefused(.ledgerUnavailable))
        }
        try FileManager.default.removeItem(at: fileURL)
        // Still not loaded: the file being readable again is not enough.
        do {
            try await registry.accept(try await list(1), now: t0)
            XCTFail("a list was installed before the stored marks were loaded")
        } catch {
            XCTAssertEqual(error as? GroupNodeAnchorStoreError, .unavailable)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        try await GroupStatusHighWaterMarks.bind(registry, to: store())
        try await registry.accept(try await list(1), now: t0)
        let held = await registry.hasMirror(issuerDID: issuerDID)
        XCTAssertTrue(held)
    }

    func testWhatARegistryHeldBeforeItWasBoundIsStoredAtTheBind() async throws {
        let registry = CredentialStatusRegistry()
        let early = try await list(3)
        try await registry.accept(early, now: t0)
        try await GroupStatusHighWaterMarks.bind(registry, to: store())
        let found = await store().load()
        XCTAssertEqual(found, .found(GroupNodeAnchor(statusHighWaterMarks: [
            issuerDID: CredentialStatusHighWaterMark(sequence: 3, payloadHash: try early.payloadHash()),
        ])))
    }

    func testOneIssuersMarkThatDoesNotFitRefusesNoOtherIssuer() async throws {
        // The store holds another list at sequence 1 than the one the
        // registry took before it was bound.
        try store().storeStatusHighWaterMarks([issuerDID: mark(1, fill: 9)])
        let registry = CredentialStatusRegistry()
        try await registry.accept(try await list(1), now: t0)
        try await GroupStatusHighWaterMarks.bind(registry, to: store())

        let other = try await otherIssuer()
        let othersList = try await list(1, from: other)
        try await registry.accept(othersList, now: t0)
        let served = await registry.hasMirror(issuerDID: other.did)
        XCTAssertTrue(served)
        guard case .found(let held) = await store().load() else { return XCTFail("no anchor") }
        XCTAssertEqual(held.statusHighWaterMarks, [
            issuerDID: mark(1, fill: 9),
            other.did: CredentialStatusHighWaterMark(sequence: 1, payloadHash: try othersList.payloadHash()),
        ])
        // The issuer itself moves on with a newer list.
        let next = try await list(2)
        try await registry.accept(next, now: t0)
        guard case .found(let later) = await store().load() else { return XCTFail("no anchor") }
        XCTAssertEqual(later.statusHighWaterMarks[issuerDID], CredentialStatusHighWaterMark(
            sequence: 2, payloadHash: try next.payloadHash()))
    }

    // MARK: Writing

    private func store(_ change: (inout FileGroupNodeAnchorStore.Operations) -> Void) -> FileGroupNodeAnchorStore {
        var operations = FileGroupNodeAnchorStore.Operations()
        change(&operations)
        return FileGroupNodeAnchorStore(directory: directory, operations: operations)
    }

    func testTheMoveIsSyncedBeforeAnAnchorIsReportedStored() async throws {
        let log = StepLog()
        let fileURL = self.fileURL
        let logged = store { operations in
            let real = operations
            operations.syncFile = { log.add("file synced"); return real.syncFile($0) }
            operations.moveIntoPlace = { log.add("moved"); return real.moveIntoPlace($0, $1) }
            operations.syncDirectory = {
                // The new file is in place when the directory is synced.
                log.add(FileManager.default.fileExists(atPath: fileURL.path) ? "directory synced" : "synced too early")
                return real.syncDirectory($0)
            }
            operations.beforeReadBack = { log.add("read back") }
        }
        try await logged.store(GroupNodeAnchor(directoryCellUUID: "cell-1"))
        XCTAssertEqual(log.all, ["file synced", "moved", "directory synced", "read back"])
        try logged.storeStatusHighWaterMarks([issuerDID: mark(1)])
        XCTAssertEqual(log.all.count, 8)
        // Storing what is held writes nothing.
        try logged.storeStatusHighWaterMarks([issuerDID: mark(1)])
        XCTAssertEqual(log.all.count, 8)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["group-node-anchor.json"])
    }

    func testAWriteThatDoesNotReachTheStorageIsNotReportedStored() async throws {
        let first = GroupNodeAnchor(directoryCellUUID: "cell-1", head: try head(1))
        try await store().store(first)
        let bytes = try Data(contentsOf: fileURL)
        let next = GroupNodeAnchor(directoryCellUUID: "cell-1", head: try head(2))

        // Before the move the old file stays, and nothing is left beside it.
        let failingBeforeTheMove = [
            store { $0.syncFile = { _ in false } },
            store { $0.moveIntoPlace = { _, _ in false } },
        ]
        for failing in failingBeforeTheMove {
            await assertStoreError(.writeFailed) { try await failing.store(next) }
            XCTAssertThrowsError(try failing.storeStatusHighWaterMarks([issuerDID: mark(1)])) { error in
                XCTAssertEqual(error as? GroupNodeAnchorStoreError, .writeFailed)
            }
            XCTAssertEqual(try Data(contentsOf: fileURL), bytes)
            XCTAssertEqual(
                try FileManager.default.contentsOfDirectory(atPath: directory.path), ["group-node-anchor.json"])
        }

        // The move that could not be synced is not reported stored. The file
        // holds the new head, and storing it again succeeds.
        let unsynced = store { $0.syncDirectory = { _ in false } }
        await assertStoreError(.writeFailed) { try await unsynced.store(next) }
        try await store().store(next)
        let found = await store().load()
        XCTAssertEqual(found, .found(next))
    }

    func testAListIsNotServedWhenItsMarkDidNotReachTheStorage() async throws {
        let failing = Flag()
        let anchorStore = store { operations in
            let real = operations
            operations.syncDirectory = { failing.isSet ? false : real.syncDirectory($0) }
        }
        let registry = CredentialStatusRegistry()
        try await GroupStatusHighWaterMarks.bind(registry, to: anchorStore)
        try await registry.accept(try await list(1), now: t0)
        failing.set()
        let revoked = try await list(2, revoked: ["urn:credential:a"])
        do {
            try await registry.accept(revoked, now: t0)
            XCTFail("a list was installed whose mark may not be on the storage")
        } catch {
            XCTAssertEqual(error as? GroupNodeAnchorStoreError, .writeFailed)
        }
        let marks = await registry.highWaterMarks()
        XCTAssertEqual(marks, [issuerDID: 1])
        let detail = await registry.statusDetail(issuerDID: issuerDID, credentialID: "urn:credential:a", now: t0)
        XCTAssertEqual(detail.sequence, 1)

        // Another issuer is not held up by it, and the list itself is taken
        // once the storage answers.
        let other = try await otherIssuer()
        let healthy = CredentialStatusRegistry()
        try await GroupStatusHighWaterMarks.bind(healthy, to: store())
        try await healthy.accept(try await list(1, from: other), now: t0)
        try await healthy.accept(revoked, now: t0)
        let status = await healthy.status(issuerDID: issuerDID, credentialID: "urn:credential:a", now: t0)
        XCTAssertEqual(status, .revoked)
    }

    func testAFileThatIsNotWhatWasWrittenIsNotReportedStored() async throws {
        let fileURL = self.fileURL
        let replaced = try await encodedFile(GroupNodeAnchor(directoryCellUUID: "cell-9"))
        let swapped = store { $0.beforeReadBack = { try? replaced.write(to: fileURL) } }
        await assertStoreError(.writeNotVerified) {
            try await swapped.store(GroupNodeAnchor(directoryCellUUID: "cell-1"))
        }
        let gone = store { $0.beforeReadBack = { try? FileManager.default.removeItem(at: fileURL) } }
        XCTAssertThrowsError(try gone.storeStatusHighWaterMarks([issuerDID: mark(1)])) { error in
            XCTAssertEqual(error as? GroupNodeAnchorStoreError, .writeNotVerified)
        }
    }

    func testWhatAnInterruptedWriteLeftIsReplaced() async throws {
        let leftover = directory.appendingPathComponent(FileGroupNodeAnchorStore.temporaryFileName)
        let elsewhere = directory.appendingPathComponent("elsewhere")
        try Data("kept".utf8).write(to: elsewhere)
        // Even a link somebody put there is removed, not written through.
        try FileManager.default.createSymbolicLink(at: leftover, withDestinationURL: elsewhere)
        try await store().store(GroupNodeAnchor(directoryCellUUID: "cell-1"))
        XCTAssertEqual(try Data(contentsOf: elsewhere), Data("kept".utf8))
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted(),
            ["elsewhere", "group-node-anchor.json"])
        let found = await store().load()
        XCTAssertEqual(found, .found(GroupNodeAnchor(directoryCellUUID: "cell-1")))
        let permissions = try FileManager.default.attributesOfItem(atPath: fileURL.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.intValue, 0o600)
    }

    // MARK: Two writers

    func testAChangeWaitsForTheDirectoryLock() async throws {
        // Another writer, here or in another process, holds the directory.
        let descriptor = open(directory.path, O_RDONLY)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        defer { close(descriptor) }
        XCTAssertEqual(flock(descriptor, LOCK_EX), 0)

        let done = Flag()
        let anchorStore = store()
        let issuerDID: String = self.issuerDID
        let marks = [issuerDID: mark(1)]
        let finished = expectation(description: "stored")
        Thread.detachNewThread {
            try? anchorStore.storeStatusHighWaterMarks(marks)
            done.set()
            finished.fulfill()
        }
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertFalse(done.isSet, "a change was made while another writer held the directory")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))

        XCTAssertEqual(flock(descriptor, LOCK_UN), 0)
        await fulfillment(of: [finished], timeout: 10)
        let found = await store().load()
        XCTAssertEqual(found, .found(GroupNodeAnchor(statusHighWaterMarks: marks)))
    }

    private static func held(in directory: URL) -> GroupNodeAnchor? {
        guard case .found(let anchor) = FileGroupNodeAnchorStore(directory: directory).loadNow() else { return nil }
        return anchor
    }

    func testTwoStoresOnOneDirectoryLoseNoUpdate() async throws {
        let rounds = 150
        let heads = try (1...rounds).map { try head(UInt64($0), fill: UInt8($0 % 250) + 1) }
        let marks = (1...rounds).map { [self.issuerDID!: mark($0)] }
        let headStore = store()
        let markStore = store()
        try await headStore.store(GroupNodeAnchor(directoryCellUUID: "cell-1"))

        let rolledBack = Flag()
        let headsDone = expectation(description: "heads")
        let marksDone = expectation(description: "marks")
        let directory: URL = self.directory
        Thread.detachNewThread {
            for head in heads {
                try? headStore.storeNow(GroupNodeAnchor(directoryCellUUID: "cell-1", head: head))
                // What was reported stored is still there.
                if Self.held(in: directory)?.head != head { rolledBack.set() }
            }
            headsDone.fulfill()
        }
        Thread.detachNewThread {
            for raised in marks {
                try? markStore.storeStatusHighWaterMarks(raised)
                if Self.held(in: directory)?.statusHighWaterMarks != raised { rolledBack.set() }
            }
            marksDone.fulfill()
        }
        await fulfillment(of: [headsDone, marksDone], timeout: 120)
        XCTAssertFalse(rolledBack.isSet, "a head or a mark went back after it was reported stored")
        let found = await store().load()
        XCTAssertEqual(found, .found(GroupNodeAnchor(
            directoryCellUUID: "cell-1", head: heads[rounds - 1], statusHighWaterMarks: marks[rounds - 1])))
    }

    // MARK: The file format

    /// A version 1 anchor file as a node wrote it. A change to how the
    /// anchor, a ledger head, a key or a status mark is written must still
    /// read this file: a file that does not read refuses every group.
    private static let version1File = #"""
    {"directoryCellUUID":"D0E5B6B0-0000-4000-8000-000000000001","head":{"headHash":"BwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwc=","nodeKey":{"algorithm":"EdDSA","curveType":"Curve25519","displayName":"anchor-store-node","publicKey":"Z0okbgJqtLux9MV4QaXjzaJrAPX0Wg47zLiYk3JzZ6k=","uuid":"node-1"},"sequence":3,"signature":"X4dENrSuIGGH2gXvWpL2a411HDwKiwJEu9yXuboTG1WurS6Ek98CCvqa9eYq+PlRV5pT3AvhIiJYJYZiD+dwBA=="},"statusHighWaterMarks":{"did:key:z6MkfixtureIssuerA":{"payloadHash":"BQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQU=","sequence":4},"did:key:z6MkfixtureIssuerB":{"sequence":2}},"version":1}
    """#

    func testAVersion1FileWrittenByAnEarlierBuildIsRead() async throws {
        let issuer = "did:key:z6MkfixtureIssuerA"
        let anchor = GroupNodeAnchor(
            directoryCellUUID: "D0E5B6B0-0000-4000-8000-000000000001",
            head: try head(3, fill: 7),
            statusHighWaterMarks: [
                issuer: mark(4, fill: 5),
                "did:key:z6MkfixtureIssuerB": mark(2, fill: nil),
            ])
        let written = try await encodedFile(anchor)
        let fixture = Data(Self.version1File.utf8)
        XCTAssertEqual(
            try JSONSerialization.jsonObject(with: written) as? NSDictionary,
            try JSONSerialization.jsonObject(with: fixture) as? NSDictionary,
            "this build writes: \(String(decoding: written, as: UTF8.self))")

        try fixture.write(to: fileURL)
        let found = await store().load()
        XCTAssertEqual(found, .found(anchor))
        // And it is an anchor the store moves on from.
        try store().storeStatusHighWaterMarks([issuer: mark(5)])
        try await store().store(GroupNodeAnchor(
            directoryCellUUID: "D0E5B6B0-0000-4000-8000-000000000001", head: try head(4)))
    }

    func testStoreErrorsAreFixedCodes() {
        let codes = GroupNodeAnchorStoreError.allCases.map(\.rawValue)
        XCTAssertEqual(codes, [
            "node_anchor_unavailable", "node_anchor_malformed", "directory_cell_changed", "head_regression",
            "head_conflict", "node_key_changed", "status_mark_regression", "status_mark_conflict",
            "node_anchor_write_failed", "node_anchor_write_not_verified", "status_marks_full",
            "status_registry_bound_to_another_store",
        ])
    }
}
