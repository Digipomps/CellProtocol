// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
import CellBaseTestSupport
@_spi(Testing) @_spi(CellRuntimeRecovery) @testable import CellBase

// The consumer's check of a group's role credential before a write that
// relies on it (design §5 "Status for consumers", G12). Valid only for the
// anchor and issuer the consumer names, on a fresh list from that issuer for
// that anchor that does not revoke the credential.
//   valid, then revoked                      testACredentialIsValidUntilTheGroupRevokesIt
//   no list, or an old one                   testWithoutAFreshListTheAnswerIsUnknown
//   another anchor or issuer                 testACredentialAskedForUnderAnotherAnchorOrIssuerIsNotValid
//   not a role credential, or altered        testAnAlteredCredentialOrOneThatIsNotARoleIsNeverValid
//   expired, or issued after now             testAnExpiredOrNotYetIssuedCredentialIsNeverValid
final class GroupCredentialStatusCheckTests: GroupHostStartTestCase {

    private struct Issued {
        var stage: GroupStage
        var holder: Identity
        var credentialID: String
        var credential: VCClaim
        var issuerDID: String
    }

    /// Far enough ahead that the credentials of this suite are in force
    /// whenever it runs: the mirror's age counts on the process clock.
    static let farValidUntil = "2099-06-30T00:00:00Z"

    private func issued(validUntil: String = farValidUntil) async throws -> Issued {
        let stage = try await startStage()
        let ada = try await identity("student:ada")
        let credentialID = try await issueRoleThroughTheGroup(stage, to: ada, validUntil: validUntil)
        return Issued(
            stage: stage, holder: ada, credentialID: credentialID,
            credential: try await credential(credentialID, of: stage, heldBy: ada),
            issuerDID: try await issuerDID(of: stage))
    }

    private func check(
        _ credential: VCClaim, _ issued: Issued, anchor: GroupAnchor? = nil, issuerDID: String? = nil, now: Date? = nil
    ) async -> GroupCredentialStatus {
        await GroupCredentialStatusCheck.check(
            credential, anchor: anchor ?? issued.stage.definition.anchor,
            issuerDID: issuerDID ?? issued.issuerDID, now: now ?? Date())
    }

    func testACredentialIsValidUntilTheGroupRevokesIt() async throws {
        let issued = try await issued()
        let first = await check(issued.credential, issued)
        XCTAssertEqual(first.decision, .valid)
        XCTAssertTrue(first.isValid)
        let sequence = try XCTUnwrap(first.sequence, "the answer names the list it used")
        XCTAssertNotNil(first.age)

        let revoke = try await createProposal(
            revokeRequest([issued.credentialID]), in: issued.stage.group, as: issued.stage.founder)
        _ = try await decide(revoke, in: issued.stage.group, as: issued.stage.founder)
        let after = await check(issued.credential, issued)
        XCTAssertEqual(after.decision, .revoked)
        XCTAssertFalse(after.isValid)
        XCTAssertGreaterThan(try XCTUnwrap(after.sequence), sequence, "the revoking list is a newer one")

        // Another credential of the group stays valid on that list.
        let grace = try await identity("student:grace")
        let graceID = try await issueRoleThroughTheGroup(issued.stage, to: grace, validUntil: Self.farValidUntil)
        let graceCredential = try await credential(graceID, of: issued.stage, heldBy: grace)
        let graceStatus = await check(graceCredential, issued)
        XCTAssertEqual(graceStatus.decision, .valid)
    }

    func testWithoutAFreshListTheAnswerIsUnknown() async throws {
        let issued = try await issued()
        let fresh = await check(issued.credential, issued)
        XCTAssertEqual(fresh.decision, .valid)

        // The mirror is older than the consumer allows. The vault hands its
        // lists to the mirror on the process clock, so age counts from there.
        let late = Date().addingTimeInterval(CredentialStatusRegistry.defaultMaximumAge + 60)
        let stale = await check(issued.credential, issued, now: late)
        XCTAssertEqual(stale.decision, .unknown)
        XCTAssertFalse(stale.isValid)

        // The mirror holds no list for the issuer.
        await CredentialStatusRegistry.shared.clear()
        let none = await check(issued.credential, issued)
        XCTAssertEqual(none.decision, .unknown)
        XCTAssertNil(none.sequence)
    }

    func testACredentialAskedForUnderAnotherAnchorOrIssuerIsNotValid() async throws {
        let issued = try await issued()
        let other = try await secondGroup()
        let otherDID = try IdentityLinkProtocolService.did(for: other.definition.custodianKey)
        XCTAssertNotEqual(otherDID, issued.issuerDID)

        let underOtherAnchor = await check(issued.credential, issued, anchor: other.definition.anchor)
        XCTAssertEqual(underOtherAnchor.decision, .anchorMismatch)
        let underOtherIssuer = await check(issued.credential, issued, issuerDID: otherDID)
        XCTAssertEqual(underOtherIssuer.decision, .issuerMismatch)
        let notADID = await check(issued.credential, issued, issuerDID: "did:example:nothing")
        XCTAssertEqual(notADID.decision, .issuerMismatch)

        // A credential that names its own issuer as the other DID: the
        // signature is not that DID's.
        var reissued = issued.credential
        reissued.issuer = .reference(otherDID)
        let claimed = await check(reissued, issued, issuerDID: otherDID)
        XCTAssertEqual(claimed.decision, .issuerMismatch)

        // A list from the right issuer that names another anchor is not this
        // group's list.
        let custodian = issued.stage.parties.custodian
        let current = await check(issued.credential, issued)
        var list = OrganizationRoleStatusList(
            organizationAnchorID: other.definition.anchor.id, issuerDID: issued.issuerDID,
            sequence: try XCTUnwrap(current.sequence) + 5,
            issuedAt: ISO8601DateFormatter().string(from: Date()), revokedCredentialIDs: [])
        list.signature = try await custodian.sign(data: try list.canonicalPayloadData())
        try await CredentialStatusRegistry.shared.accept(list)
        let foreignList = await check(issued.credential, issued)
        XCTAssertEqual(foreignList.decision, .anchorMismatch)
        XCTAssertEqual(foreignList.sequence, list.sequence)
    }

    func testAnAlteredCredentialOrOneThatIsNotARoleIsNeverValid() async throws {
        let issued = try await issued()
        var noRoleType = issued.credential
        noRoleType.type = noRoleType.type.filter { $0 != OrganizationRoleCredential.genericType }
        let notRole = await check(noRoleType, issued)
        XCTAssertEqual(notRole.decision, .notARoleCredential)
        var noID = issued.credential
        noID.id = ""
        let withoutID = await check(noID, issued)
        XCTAssertEqual(withoutID.decision, .notARoleCredential)

        // The subject's role changed after signing: the signature fails.
        var promoted = issued.credential
        XCTAssertNotEqual(promoted.credentialSubject[OrganizationRoleCredential.Field.role], .string(TestRole.supervisor))
        promoted.credentialSubject[OrganizationRoleCredential.Field.role] = .string(TestRole.supervisor)
        let changed = await check(promoted, issued)
        XCTAssertEqual(changed.decision, .issuerMismatch)
        // The unaltered credential is still valid.
        let original = await check(issued.credential, issued)
        XCTAssertEqual(original.decision, .valid)
    }

    func testAnExpiredOrNotYetIssuedCredentialIsNeverValid() async throws {
        // A role that ends a minute from now on the process clock, which is
        // the clock the mirror's age counts on.
        let ends = Date().addingTimeInterval(60)
        let until = IdentityLinkProtocolService.iso8601(ends)
        let issued = try await issued(validUntil: until)
        XCTAssertEqual(
            issued.credential.credentialSubject[OrganizationRoleCredential.Field.validUntil], .string(until))
        let inForce = await check(issued.credential, issued, now: ends.addingTimeInterval(-30))
        XCTAssertEqual(inForce.decision, .valid)

        // Never revoked, the mirror still fresh: past validUntil it is not
        // good to act on.
        let afterEnd = ends.addingTimeInterval(60)
        let expired = await check(issued.credential, issued, now: afterEnd)
        XCTAssertEqual(expired.decision, .expired)
        XCTAssertFalse(expired.isValid)
        let mirror = await CredentialStatusRegistry.shared.statusDetail(
            issuerDID: issued.issuerDID, credentialID: issued.credentialID, now: afterEnd)
        XCTAssertEqual(mirror.decision, .valid, "the mirror alone would have let it through")

        // Asked before the issuer's clock says it was issued, beyond the
        // allowance for clocks that differ.
        let early = issued.credential.issuanceDate
            .addingTimeInterval(-GroupCredentialStatusCheck.issuanceClockAllowance - 60)
        let notYet = await check(issued.credential, issued, now: early)
        XCTAssertEqual(notYet.decision, .notYetValid)
        let withinAllowance = await check(
            issued.credential, issued,
            now: issued.credential.issuanceDate.addingTimeInterval(-GroupCredentialStatusCheck.issuanceClockAllowance + 60))
        XCTAssertNotEqual(withinAllowance.decision, .notYetValid)

        // A bare date ends no later than the day it names begins, in UTC;
        // anything else is not read, and a credential without a readable
        // end is not valid.
        XCTAssertEqual(
            GroupCredentialStatusCheck.validUntil("2027-06-30"),
            ISO8601DateFormatter().date(from: "2027-06-30T00:00:00Z"))
        XCTAssertNil(GroupCredentialStatusCheck.validUntil("30.06.2027"))
        var unreadable = issued.credential
        unreadable.credentialSubject[OrganizationRoleCredential.Field.validUntil] = nil
        let withoutEnd = await check(unreadable, issued, now: ends.addingTimeInterval(-30))
        XCTAssertNotEqual(withoutEnd.decision, .valid)
    }
}
