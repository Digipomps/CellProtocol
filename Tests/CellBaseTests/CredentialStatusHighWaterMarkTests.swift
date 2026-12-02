// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@testable import CellBase

/// The status mirror's high-water mark and the detail lookup. Each test uses
/// its own registry, so the process singleton is left alone.
final class CredentialStatusHighWaterMarkTests: XCTestCase {
    private var vault: EphemeralIdentityVault!
    private var custodian: SoftwareOrganizationKeyCustodian!
    private var issuerDID: String!
    private let anchorID = "entity:status-high-water"
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() async throws {
        vault = EphemeralIdentityVault()
        guard let identity = await vault.identity(for: "status-issuer", makeNewIfNotFound: true) else {
            throw IdentityVaultError.noVaultIdentity
        }
        custodian = SoftwareOrganizationKeyCustodian(identity: identity)
        issuerDID = try IdentityLinkProtocolService.did(for: try await custodian.publicKey())
    }

    // MARK: high-water mark

    func testMarksFollowAcceptedSequenceAndAreClearedByClear() async throws {
        let registry = CredentialStatusRegistry()
        var marks = await registry.highWaterMarks()
        XCTAssertEqual(marks, [:])

        try await registry.accept(try await list(1), now: t0)
        try await registry.accept(try await list(3, revoked: ["urn:credential:a"]), now: t0)
        marks = await registry.highWaterMarks()
        XCTAssertEqual(marks, [issuerDID: 3])

        // A refused list leaves the mark where it was.
        await assertRefused(.sequenceNotNewer(current: 3, offered: 2)) {
            try await registry.accept(try await self.list(2), now: self.t0)
        }
        marks = await registry.highWaterMarks()
        XCTAssertEqual(marks, [issuerDID: 3])

        await registry.clear()
        marks = await registry.highWaterMarks()
        XCTAssertEqual(marks, [:])
        let held = await registry.hasMirror(issuerDID: issuerDID)
        XCTAssertFalse(held)
        // With the marks gone the registry starts over, as before this change.
        try await registry.accept(try await list(1), now: t0)
    }

    func testRollbackAfterRestartIsRefusedWithoutAMirror() async throws {
        let first = try await list(1)
        let revoked = try await list(2, revoked: ["urn:credential:a"])

        let before = CredentialStatusRegistry()
        try await before.accept(first, now: t0)
        try await before.accept(revoked, now: t0)
        let saved = await before.highWaterMarks()

        // Restart: a new registry holds no mirror, only the saved marks.
        let after = CredentialStatusRegistry()
        await after.restoreHighWaterMarks(saved)
        let held = await after.hasMirror(issuerDID: issuerDID)
        XCTAssertFalse(held)

        await assertRefused(.sequenceBelowHighWaterMark(mark: 2, offered: 1)) {
            try await after.accept(first, now: self.t0)
        }
        // The refusal does not create a mirror: the issuer still reads unknown.
        var status = await after.status(issuerDID: issuerDID, credentialID: "urn:credential:a", now: t0)
        XCTAssertEqual(status, .unknown)

        // Sequence-only marks cannot recognise the list the node had, so the
        // list at the mark is refused too and the issuer stays unknown.
        await assertRefused(.notTheListAtHighWaterMark(sequence: 2)) {
            try await after.accept(revoked, now: self.t0)
        }
        status = await after.status(issuerDID: issuerDID, credentialID: "urn:credential:a", now: t0)
        XCTAssertEqual(status, .unknown)
        // A strictly newer list is taken.
        try await after.accept(try await list(3, revoked: ["urn:credential:a"]), now: t0)
        status = await after.status(issuerDID: issuerDID, credentialID: "urn:credential:a", now: t0)
        XCTAssertEqual(status, .revoked)

        // With the saved records the list at the mark is recognised and taken back.
        let records = await before.highWaterMarkRecords()
        XCTAssertEqual(records, [issuerDID: CredentialStatusHighWaterMark(sequence: 2,
                                                                          payloadHash: try revoked.payloadHash())])
        let withRecords = CredentialStatusRegistry()
        await withRecords.restoreHighWaterMarkRecords(records)
        await assertRefused(.sequenceBelowHighWaterMark(mark: 2, offered: 1)) {
            try await withRecords.accept(first, now: self.t0)
        }
        try await withRecords.accept(revoked, now: t0)
        status = await withRecords.status(issuerDID: issuerDID, credentialID: "urn:credential:a", now: t0)
        XCTAssertEqual(status, .revoked)

        // Without restored marks the same rollback is not detectable.
        let unprotected = CredentialStatusRegistry()
        try await unprotected.accept(first, now: t0)
    }

    /// The fork after a restart: only the mark is held, and a second validly
    /// signed list at the mark's sequence is offered instead of the one the
    /// node had.
    func testEqualSequenceWithADifferentListIsRefusedWithoutAMirror() async throws {
        let revoked = try await list(2, revoked: ["urn:credential:a"])
        let fork = try await list(2, revoked: ["urn:credential:b"])
        XCTAssertNotEqual(revoked, fork)
        XCTAssertTrue(fork.signatureIsValid())

        let before = CredentialStatusRegistry()
        try await before.accept(revoked, now: t0)
        let records = await before.highWaterMarkRecords()
        let sequences = await before.highWaterMarks()

        let after = CredentialStatusRegistry()
        await after.restoreHighWaterMarkRecords(records)
        await assertRefused(.notTheListAtHighWaterMark(sequence: 2)) {
            try await after.accept(fork, now: self.t0)
        }
        var held = await after.hasMirror(issuerDID: issuerDID)
        XCTAssertFalse(held)
        var status = await after.status(issuerDID: issuerDID, credentialID: "urn:credential:a", now: t0)
        XCTAssertEqual(status, .unknown, "the fork must not make the revoked credential read valid")
        let unchanged = await after.highWaterMarkRecords()
        XCTAssertEqual(unchanged, records)

        // The list the node had is taken back, and then the fork is refused
        // by the mirror as before.
        try await after.accept(revoked, now: t0)
        status = await after.status(issuerDID: issuerDID, credentialID: "urn:credential:a", now: t0)
        XCTAssertEqual(status, .revoked)
        await assertRefused(.sequenceNotNewer(current: 2, offered: 2)) {
            try await after.accept(fork, now: self.t0)
        }

        // Sequence-only marks: the fork is refused as well.
        let sequenceOnly = CredentialStatusRegistry()
        await sequenceOnly.restoreHighWaterMarks(sequences)
        await assertRefused(.notTheListAtHighWaterMark(sequence: 2)) {
            try await sequenceOnly.accept(fork, now: self.t0)
        }
        held = await sequenceOnly.hasMirror(issuerDID: issuerDID)
        XCTAssertFalse(held)
    }

    func testEqualSequenceWithADifferentListIsRefusedWhileMirrored() async throws {
        let revoked = try await list(2, revoked: ["urn:credential:a"])
        let sameSequenceOtherContent = try await list(2)

        let registry = CredentialStatusRegistry()
        try await registry.accept(revoked, now: t0)
        await assertRefused(.sequenceNotNewer(current: 2, offered: 2)) {
            try await registry.accept(sameSequenceOtherContent, now: self.t0)
        }
        let status = await registry.status(issuerDID: issuerDID, credentialID: "urn:credential:a", now: t0)
        XCTAssertEqual(status, .revoked, "the refused list did not replace the mirror")

        // The identical list is still the heartbeat and refreshes the mirror.
        try await registry.accept(revoked, now: t0.addingTimeInterval(900))
        let refreshed = await registry.statusDetail(issuerDID: issuerDID, credentialID: "urn:credential:a",
                                                    now: t0.addingTimeInterval(900))
        XCTAssertEqual(refreshed.decision, .revoked)
        XCTAssertEqual(refreshed.refreshedAt, t0.addingTimeInterval(900))
    }

    func testRestoredRecordsFillInAHashButNeverReplaceOne() async throws {
        let revoked = try await list(2, revoked: ["urn:credential:a"])
        let fork = try await list(2, revoked: ["urn:credential:b"])
        let hash = try revoked.payloadHash()

        let registry = CredentialStatusRegistry()
        await registry.restoreHighWaterMarks([issuerDID: 2])
        await registry.restoreHighWaterMarkRecords([issuerDID: .init(sequence: 2, payloadHash: hash)])
        var records = await registry.highWaterMarkRecords()
        XCTAssertEqual(records[issuerDID]?.payloadHash, hash, "a missing hash is filled in")

        await registry.restoreHighWaterMarkRecords([issuerDID: .init(sequence: 2, payloadHash: try fork.payloadHash())])
        await registry.restoreHighWaterMarks([issuerDID: 2])
        records = await registry.highWaterMarkRecords()
        XCTAssertEqual(records[issuerDID], .init(sequence: 2, payloadHash: hash), "a held hash is kept")

        try await registry.accept(revoked, now: t0)
        // An equal restored mark leaves the mirror in place.
        await registry.restoreHighWaterMarkRecords([issuerDID: .init(sequence: 2, payloadHash: try fork.payloadHash())])
        let held = await registry.hasMirror(issuerDID: issuerDID)
        XCTAssertTrue(held)

        // The record survives a save as JSON.
        let saved = try JSONEncoder().encode(records)
        let loaded = try JSONDecoder().decode([String: CredentialStatusHighWaterMark].self, from: saved)
        XCTAssertEqual(loaded, records)
    }

    // MARK: saver

    func testSaverRunsBeforeTheListIsServedAndAFailedSaveRefusesTheList() async throws {
        let store = MarkStore()
        let registry = CredentialStatusRegistry()
        await registry.setHighWaterMarkSaver { try store.save($0) }

        let first = try await list(4)
        try await registry.accept(first, now: t0)
        XCTAssertEqual(store.saved, [[issuerDID: .init(sequence: 4, payloadHash: try first.payloadHash())]])

        // A heartbeat and a refused list do not save.
        try await registry.accept(first, now: t0.addingTimeInterval(60))
        await assertRefused(.sequenceNotNewer(current: 4, offered: 3)) {
            try await registry.accept(try await self.list(3), now: self.t0)
        }
        XCTAssertEqual(store.saved.count, 1)

        // The save fails: the revoking list is not installed and the mark does
        // not move, so nothing is served that a restart could roll back.
        let revoking = try await list(5, revoked: ["urn:credential:a"])
        store.fail = true
        do {
            try await registry.accept(revoking, now: t0)
            XCTFail("accepted although the mark could not be saved")
        } catch {
            XCTAssertTrue(error is MarkStore.Failure)
        }
        var detail = await registry.statusDetail(issuerDID: issuerDID, credentialID: "urn:credential:a", now: t0)
        XCTAssertEqual(detail.sequence, 4)
        XCTAssertEqual(detail.decision, .valid)
        var marks = await registry.highWaterMarks()
        XCTAssertEqual(marks, [issuerDID: 4])

        // The save works: what is on disk covers the list before it is served.
        store.fail = false
        try await registry.accept(revoking, now: t0)
        XCTAssertEqual(store.saved.last?[issuerDID]?.sequence, 5)
        detail = await registry.statusDetail(issuerDID: issuerDID, credentialID: "urn:credential:a", now: t0)
        XCTAssertEqual(detail.decision, .revoked)

        // Crash right after: a restart from the saved marks refuses list 4.
        let restarted = CredentialStatusRegistry()
        await restarted.restoreHighWaterMarkRecords(store.saved.last ?? [:])
        await assertRefused(.sequenceBelowHighWaterMark(mark: 5, offered: 4)) {
            try await restarted.accept(first, now: self.t0)
        }

        // Without a saver accept works as before.
        await registry.setHighWaterMarkSaver(nil)
        try await registry.accept(try await list(6), now: t0)
        XCTAssertEqual(store.saved.count, 2)
        marks = await registry.highWaterMarks()
        XCTAssertEqual(marks, [issuerDID: 6])
    }

    func testRestoreNeverLowersAMarkAndDropsAMirrorBelowIt() async throws {
        let registry = CredentialStatusRegistry()
        try await registry.accept(try await list(4), now: t0)

        await registry.restoreHighWaterMarks([issuerDID: 2, "did:key:other": 7])
        var marks = await registry.highWaterMarks()
        XCTAssertEqual(marks, [issuerDID: 4, "did:key:other": 7])
        var held = await registry.hasMirror(issuerDID: issuerDID)
        XCTAssertTrue(held, "a lower restored mark changes nothing")

        await registry.restoreHighWaterMarks([issuerDID: 6])
        marks = await registry.highWaterMarks()
        XCTAssertEqual(marks[issuerDID], 6)
        held = await registry.hasMirror(issuerDID: issuerDID)
        XCTAssertFalse(held, "a mirror below the restored mark is not trusted")
        let status = await registry.status(issuerDID: issuerDID, credentialID: "urn:credential:a", now: t0)
        XCTAssertEqual(status, .unknown)

        await assertRefused(.sequenceBelowHighWaterMark(mark: 6, offered: 5)) {
            try await registry.accept(try await self.list(5), now: self.t0)
        }
        await assertRefused(.notTheListAtHighWaterMark(sequence: 6)) {
            try await registry.accept(try await self.list(6), now: self.t0)
        }
        try await registry.accept(try await list(7), now: t0)
    }

    // MARK: detail lookup

    func testDetailIsUnknownWithoutMirrorAndWhenTooOldAndExposesTheSequence() async throws {
        let registry = CredentialStatusRegistry()

        let none = await registry.statusDetail(issuerDID: issuerDID, credentialID: "urn:credential:a", now: t0)
        XCTAssertEqual(none, CredentialStatusDetail(decision: .unknown))
        XCTAssertNil(none.sequence)
        XCTAssertNil(none.refreshedAt)
        XCTAssertNil(none.age)
        XCTAssertNil(none.organizationAnchorID)

        // Marks alone are not a mirror.
        await registry.restoreHighWaterMarks([issuerDID: 0])
        let marksOnly = await registry.statusDetail(issuerDID: issuerDID, credentialID: "urn:credential:a", now: t0)
        XCTAssertEqual(marksOnly, CredentialStatusDetail(decision: .unknown))

        try await registry.accept(try await list(1), now: t0)
        try await registry.accept(try await list(2, revoked: ["urn:credential:a"]), now: t0)

        let fresh = await registry.statusDetail(issuerDID: issuerDID, credentialID: "urn:credential:a",
                                                now: t0.addingTimeInterval(30))
        XCTAssertEqual(fresh, CredentialStatusDetail(decision: .revoked, sequence: 2, refreshedAt: t0, age: 30,
                                                     organizationAnchorID: anchorID))
        let other = await registry.statusDetail(issuerDID: issuerDID, credentialID: "urn:credential:b",
                                                now: t0.addingTimeInterval(30))
        XCTAssertEqual(other.decision, .valid)
        XCTAssertEqual(other.sequence, 2)

        // Exactly at the limit is still current; one second later is not.
        let limit = CredentialStatusRegistry.defaultMaximumAge
        let atLimit = await registry.statusDetail(issuerDID: issuerDID, credentialID: "urn:credential:a",
                                                  now: t0.addingTimeInterval(limit))
        XCTAssertEqual(atLimit.decision, .revoked)
        let stale = await registry.statusDetail(issuerDID: issuerDID, credentialID: "urn:credential:a",
                                                now: t0.addingTimeInterval(limit + 1))
        XCTAssertEqual(stale.decision, .unknown)
        XCTAssertEqual(stale.sequence, 2, "a too-old mirror still says which list it holds")
        XCTAssertEqual(stale.refreshedAt, t0)
        XCTAssertEqual(stale.age, limit + 1)
        XCTAssertEqual(stale.organizationAnchorID, anchorID)

        // A caller's own, tighter limit is honoured.
        let tight = await registry.statusDetail(issuerDID: issuerDID, credentialID: "urn:credential:b",
                                                now: t0.addingTimeInterval(30), maximumAge: 10)
        XCTAssertEqual(tight.decision, .unknown)
    }

    func testDetailDecisionAlwaysEqualsStatus() async throws {
        let registry = CredentialStatusRegistry()
        try await registry.accept(try await list(1, revoked: ["urn:credential:a"]), now: t0)
        let limit = CredentialStatusRegistry.defaultMaximumAge
        for issuer in [issuerDID!, "did:key:unmirrored"] {
            for credentialID in ["urn:credential:a", "urn:credential:b"] {
                for offset in [-5, 0, limit, limit + 1] {
                    let now = t0.addingTimeInterval(offset)
                    let status = await registry.status(issuerDID: issuer, credentialID: credentialID, now: now)
                    let detail = await registry.statusDetail(issuerDID: issuer, credentialID: credentialID, now: now)
                    XCTAssertEqual(detail.decision, status, "\(issuer) \(credentialID) \(offset)")
                }
            }
        }
    }

    // MARK: helpers

    private final class MarkStore: @unchecked Sendable {
        struct Failure: Error {}
        private let lock = NSLock()
        private var _saved: [[String: CredentialStatusHighWaterMark]] = []
        private var _fail = false

        var saved: [[String: CredentialStatusHighWaterMark]] {
            lock.lock(); defer { lock.unlock() }
            return _saved
        }
        var fail: Bool {
            get { lock.lock(); defer { lock.unlock() }; return _fail }
            set { lock.lock(); defer { lock.unlock() }; _fail = newValue }
        }
        func save(_ marks: [String: CredentialStatusHighWaterMark]) throws {
            lock.lock(); defer { lock.unlock() }
            if _fail { throw Failure() }
            _saved.append(marks)
        }
    }

    private func list(_ sequence: Int, revoked: [String] = []) async throws -> OrganizationRoleStatusList {
        var list = OrganizationRoleStatusList(
            organizationAnchorID: anchorID, issuerDID: issuerDID, sequence: sequence,
            issuedAt: IdentityLinkProtocolService.iso8601(t0), revokedCredentialIDs: revoked)
        list.signature = try await custodian.sign(try list.canonicalPayloadData())
        XCTAssertTrue(list.signatureIsValid())
        return list
    }

    private func assertRefused(_ expected: CredentialStatusMirrorError, file: StaticString = #filePath,
                               line: UInt = #line, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("accepted, expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? CredentialStatusMirrorError, expected, file: file, line: line)
        }
    }
}
