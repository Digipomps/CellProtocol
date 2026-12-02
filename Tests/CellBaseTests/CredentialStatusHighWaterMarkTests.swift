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

        // The list at the mark is what the node had; it is taken back.
        try await after.accept(revoked, now: t0)
        status = await after.status(issuerDID: issuerDID, credentialID: "urn:credential:a", now: t0)
        XCTAssertEqual(status, .revoked)

        // Without restored marks the same rollback is not detectable.
        let unprotected = CredentialStatusRegistry()
        try await unprotected.accept(first, now: t0)
    }

    func testEqualSequenceWithADifferentListIsRefused() async throws {
        let revoked = try await list(2, revoked: ["urn:credential:a"])
        let sameSequenceOtherContent = try await list(2)
        XCTAssertNotEqual(revoked, sameSequenceOtherContent)
        XCTAssertTrue(sameSequenceOtherContent.signatureIsValid())

        let registry = CredentialStatusRegistry()
        await registry.restoreHighWaterMarks([issuerDID: 2])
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
        try await registry.accept(try await list(6), now: t0)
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
        await registry.restoreHighWaterMarks([issuerDID: 1])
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
