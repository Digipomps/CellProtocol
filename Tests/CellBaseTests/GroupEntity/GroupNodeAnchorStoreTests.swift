// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@testable import CellBase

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

    private func list(_ sequence: Int, revoked: [String] = []) async throws -> OrganizationRoleStatusList {
        var list = OrganizationRoleStatusList(
            organizationAnchorID: "entity:anchor-store", issuerDID: issuerDID, sequence: sequence,
            issuedAt: IdentityLinkProtocolService.iso8601(t0), revokedCredentialIDs: revoked)
        list.signature = try await custodian.sign(try list.canonicalPayloadData())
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
            // An issuer the store knows is missing.
            ([issuerDID: mark(6)], .statusMarkRegression),
            ([:], .statusMarkRegression),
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
        // The same marks, a hash for a mark that had none, and higher marks.
        try store().storeStatusHighWaterMarks([issuerDID: mark(5), "did:key:b": mark(2, fill: 3)])
        try store().storeStatusHighWaterMarks([issuerDID: mark(6, fill: 1), "did:key:b": mark(2, fill: 3)])
        let found = await store().load()
        XCTAssertEqual(found, .found(GroupNodeAnchor(
            statusHighWaterMarks: [issuerDID: mark(6, fill: 1), "did:key:b": mark(2, fill: 3)])))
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

    func testStoreErrorsAreFixedCodes() {
        let codes = GroupNodeAnchorStoreError.allCases.map(\.rawValue)
        XCTAssertEqual(codes, [
            "node_anchor_unavailable", "node_anchor_malformed", "directory_cell_changed", "head_regression",
            "head_conflict", "node_key_changed", "status_mark_regression", "status_mark_conflict",
            "node_anchor_write_failed", "node_anchor_write_not_verified",
        ])
    }
}
