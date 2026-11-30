// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

//
//  purpose://candidate.entitetsutvidelse.parity-fixtures (C1)
//  test.utvidelse.parity-fixtures
//
//  One set of signed samples for the two decisions every scaffold must make
//  alike: may this key be admitted on a link credential made elsewhere, and
//  does this status list let an admitted link be used. Swift, Python and Go
//  read the same file and must give the same answer and the same code, row
//  by row. Keys are the public test keys of fixtures/interop/v1.
//
//  Regenerate (Linux, where swift-crypto's Ed25519 is deterministic):
//    HAVEN_WRITE_LINK_FIXTURES=1 swift test --filter EntityLinkParityFixturesTests
//  Verify (any platform, always runs):
//    swift test --filter EntityLinkParityFixturesTests
//

import Foundation
import XCTest
@testable import CellBase

final class EntityLinkParityFixturesTests: XCTestCase {
    private typealias Fixed = InteropFixturesV1Tests
    private typealias Party = InteropFixturesV1Tests.Party

    struct AdmissionRow: Codable {
        var id: String
        var description: String
        var credential: VCClaim
        var presentation: VCPresentation
        var issuer: IdentityPublicKeyDescriptor
        var owner: IdentityPublicKeyDescriptor
        var challenge: Data
        var requireFreshAuthEvidence: Bool
        /// What the host's own passkey check answers, when it is asked.
        var verifierAccepts: Bool
        /// "admitted", or the refusal code.
        var expect: String
    }

    struct StatusRow: Codable {
        var id: String
        var description: String
        var envelope: EntityLinkStatusEnvelope
        var ownerKey: IdentityPublicKeyDescriptor
        var now: String
        var credentialID: String
        /// "on_fresh_list", "not_on_list", or the refusal code.
        var expect: String
    }

    struct File: Codable {
        var version: Int
        var verifyAt: String
        var identityDomain: String
        var presentationDomain: String
        var admission: [AdmissionRow]
        var status: [StatusRow]
    }

    static let identityDomain = "private"
    static let presentationDomain = "next-host.example"
    static let challenge = InteropFixturesV1Tests.bytes("link-admission-challenge")
    static let statusKey = InteropFixturesV1Tests.party("status-authority", uuid: "6F1C2B0A-0000-4000-8000-0000005A7A05")

    static var fixtureURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("fixtures/entity-link/v1/link-fixtures.v1.json")
    }

    // MARK: - Building

    private static func credential(
        _ number: Int, holder: Party = Fixed.bob, issuer: Party = Fixed.alice,
        scopes: [String] = [IdentityLinkScope.sameEntity], domains: [String] = [identityDomain],
        validUntil: String = "2026-11-26T12:00:00Z",
        evidence: ((Data) -> IdentityLinkFreshAuthEvidence)? = nil
    ) async throws -> VCClaim {
        let requestHash = Fixed.bytes("link-request-\(number)")
        let subject = SameEntityIdentityLinkCredentialSubject(
            id: try IdentityLinkProtocolService.did(for: holder.descriptor),
            entityBinding: EntityBindingDescriptor(
                mode: .localEntityAnchor, entityAnchorReference: "cell:///EntityAnchor", audience: "staging.haven.digipomps.org"),
            linkedIdentity: holder.descriptor,
            approvedDomains: domains,
            approvedIdentityContexts: ["default"],
            approvedScopes: scopes,
            enrollmentRequestHash: requestHash,
            assuranceSource: "fresh_auth_and_possession",
            assuranceLevel: "high",
            validUntil: validUntil,
            freshAuthEvidence: evidence?(requestHash))
        var claim = try await VCClaim(
            type: "SameEntityIdentityLinkCredential",
            issuerIdentity: issuer.identity,
            subjectIdentity: IdentityLinkProtocolService.identity(from: holder.descriptor),
            credentialSubject: try IdentityLinkProtocolService.object(from: subject))
        claim.id = "cell:///identity/\(holder.uuid)/claims/C1A10000-0000-4000-8000-\(String(format: "%012d", number))"
        claim.issuanceDate = Fixed.rfc3339("2026-10-27T11:59:30Z")
        claim.proof.created = Fixed.rfc3339("2026-10-27T11:59:30Z")
        claim.proof.signatureData = try issuer.sign(try Fixed.unsignedClaimData(claim))
        return claim
    }

    private static func passkey(over hash: Data) -> IdentityLinkFreshAuthEvidence {
        IdentityLinkFreshAuthEvidence(
            method: "webauthn", challenge: hash, performedAt: "2026-10-27T11:59:25Z",
            credentialID: Fixed.bytes("passkey-credential", count: 16))
    }

    private static func statusEnvelope(
        valid: [String], issuedAt: String, owner: Party = Fixed.alice, authority: Party = statusKey,
        designationSigner: Party? = nil, listSigner: Party? = nil
    ) throws -> EntityLinkStatusEnvelope {
        var designation = EntityLinkStatusAuthority(
            ownerUUID: owner.uuid, authority: authority.descriptor, designatedAt: "2026-10-01T08:00:00Z")
        designation.signature = try (designationSigner ?? owner).sign(try designation.canonicalPayloadData())
        var list = EntityLinkStatusList(
            ownerUUID: owner.uuid, issuedAt: issuedAt, validCredentialIDs: valid, authorityUUID: authority.uuid)
        list.signature = try (listSigner ?? authority).sign(try list.canonicalPayloadData())
        return EntityLinkStatusEnvelope(designation: designation, list: list)
    }

    static func build() async throws -> File {
        let alice = Fixed.alice, bob = Fixed.bob, mallory = Fixed.mallory
        var admission: [AdmissionRow] = []
        func row(
            _ id: String, _ description: String, _ credential: VCClaim, _ presentation: VCPresentation,
            issuer: Party = alice, requireFreshAuthEvidence: Bool = false, verifierAccepts: Bool = true, expect: String
        ) {
            admission.append(AdmissionRow(
                id: id, description: description, credential: credential, presentation: presentation,
                issuer: issuer.descriptor, owner: alice.descriptor, challenge: challenge,
                requireFreshAuthEvidence: requireFreshAuthEvidence, verifierAccepts: verifierAccepts, expect: expect))
        }
        func shown(_ credential: VCClaim, by holder: Party = bob, challenge: Data = challenge) async throws -> VCPresentation {
            try await Fixed.presentation(of: credential, holder: holder, challenge: challenge, domain: presentationDomain)
        }

        let whole = try await credential(1)
        row("admission.whole-link", "Hel lenke utstedt av eiernøkkelen, vist av nøkkelen den gjelder.",
            whole, try await shown(whole), expect: "admitted")

        let scoped = try await credential(2, scopes: ["chat.read", "chat.write"])
        row("admission.scoped-link", "Avgrenset lenke: gir ikke nøkkelen plass som entiteten.",
            scoped, try await shown(scoped), expect: "link_credential_not_whole")

        let expired = try await credential(3, validUntil: "2026-10-27T11:59:59Z")
        row("admission.expired", "Beviset gikk ut ett sekund før verten ser på det.",
            expired, try await shown(expired), expect: "link_credential_expired")

        let foreign = try await credential(4, issuer: mallory)
        row("admission.foreign-issuer", "Utstedt og signert av en nøkkel som ikke er entiteten.",
            foreign, try await shown(foreign), issuer: mallory, expect: "link_credential_issuer_is_not_the_entity")

        row("admission.another-key", "Bobs bevis vist av en annen nøkkel, i eget navn.",
            whole, try await shown(whole, by: mallory), expect: "link_presentation_holder_mismatch")

        var copied = try await shown(whole)
        copied.proof.signatureData = try mallory.sign(try copied.canonicalPayloadData())
        row("admission.copied-without-key", "Kopi av beviset og nøkkelbeskrivelsen, signert uten Bobs privatnøkkel.",
            whole, copied, expect: "link_presentation_invalid")

        row("admission.another-challenge", "Riktig signert svar på en annen utfordring enn vertens.",
            whole, try await shown(whole, challenge: Fixed.bytes("some-other-challenge")), expect: "link_presentation_invalid")

        let elsewhere = try await credential(5, domains: ["scaffold"])
        row("admission.domain-not-approved", "Lenken gjelder et annet identitetsdomene enn cellens.",
            elsewhere, try await shown(elsewhere), expect: "link_credential_domain_not_approved")

        var stretched = try await credential(6, validUntil: "2026-10-27T11:59:59Z")
        var stretchedSubject: SameEntityIdentityLinkCredentialSubject =
            try IdentityLinkProtocolService.decodeObject(stretched.credentialSubject)
        stretchedSubject.validUntil = "2027-10-27T12:00:00Z"
        stretched.credentialSubject = try IdentityLinkProtocolService.object(from: stretchedSubject)
        row("admission.tampered-credential", "Utløpstiden er skrevet om etter at entiteten signerte.",
            stretched, try await shown(stretched), expect: "link_credential_signature_invalid")

        row("admission.fresh-passkey-missing", "Verten krever passkey-bekreftelse; beviset har ingen.",
            whole, try await shown(whole), requireFreshAuthEvidence: true, expect: "link_credential_fresh_auth_missing")

        let confirmed = try await credential(7, evidence: passkey(over:))
        row("admission.fresh-passkey", "Passkey-bekreftelse over forespørselens hash, og vertens egen sjekk godtar den.",
            confirmed, try await shown(confirmed), requireFreshAuthEvidence: true, expect: "admitted")
        row("admission.fresh-passkey-verifier-says-no", "Samme bevis, men vertens egen sjekk godtar ikke bekreftelsen.",
            confirmed, try await shown(confirmed), requireFreshAuthEvidence: true, verifierAccepts: false,
            expect: "link_credential_fresh_auth_invalid")

        let reused = try await credential(8, evidence: { _ in passkey(over: Fixed.bytes("another-request")) })
        row("admission.fresh-passkey-other-request", "Bekreftelsen er gitt over noe annet enn denne lenkeforespørselen.",
            reused, try await shown(reused), requireFreshAuthEvidence: true, expect: "link_credential_fresh_auth_invalid")

        var status: [StatusRow] = []
        func statusRow(_ id: String, _ description: String, _ envelope: EntityLinkStatusEnvelope,
                       ownerKey: Party = alice, now: String = Fixed.verifyAtISO, expect: String) {
            status.append(StatusRow(id: id, description: description, envelope: envelope, ownerKey: ownerKey.descriptor,
                                    now: now, credentialID: whole.id, expect: expect))
        }
        let fresh = try statusEnvelope(valid: [whole.id, confirmed.id], issuedAt: "2026-10-27T11:55:00Z")
        statusRow("status.on-fresh-list", "Fem minutter gammel liste som nevner beviset.", fresh, expect: "on_fresh_list")
        statusRow("status.ten-minutes-to-the-second", "Listen er nøyaktig ti minutter gammel.",
                  fresh, now: "2026-10-27T12:05:00Z", expect: "on_fresh_list")
        statusRow("status.too-old", "Ett sekund over ti minutter.", fresh, now: "2026-10-27T12:05:01Z", expect: "link_status_list_too_old")
        statusRow("status.not-on-list", "Fersk liste uten beviset: lenken er trukket, eller ankeret har aldri sett den.",
                  try statusEnvelope(valid: [confirmed.id], issuedAt: "2026-10-27T11:59:00Z"), expect: "not_on_list")
        statusRow("status.from-the-future", "Datert to minutter foran vertens klokke.",
                  try statusEnvelope(valid: [whole.id], issuedAt: "2026-10-27T12:02:00Z"), expect: "link_status_list_from_the_future")
        statusRow("status.signed-by-another-key", "Listen er signert av en annen nøkkel enn den eieren pekte ut.",
                  try statusEnvelope(valid: [whole.id], issuedAt: "2026-10-27T11:59:00Z", listSigner: mallory),
                  expect: "link_status_list_not_signed_by_authority")
        statusRow("status.linked-key-names-itself", "En lenket nøkkel peker ut seg selv som den som går god for lenkene.",
                  try statusEnvelope(valid: [whole.id], issuedAt: "2026-10-27T11:59:00Z", authority: bob, designationSigner: bob),
                  expect: "link_status_authority_not_designated_by_owner")
        statusRow("status.another-entity", "En annen entitets liste levert som denne entitetens.",
                  try statusEnvelope(valid: [whole.id], issuedAt: "2026-10-27T11:59:00Z", owner: mallory),
                  expect: "link_status_wrong_entity")
        var padded = try statusEnvelope(valid: [confirmed.id], issuedAt: "2026-10-27T11:59:00Z")
        padded.list.validCredentialIDs = [whole.id, confirmed.id].sorted()
        statusRow("status.tampered-list", "Beviset er skrevet inn i listen etter signering.",
                  padded, expect: "link_status_list_not_signed_by_authority")

        return File(version: 1, verifyAt: Fixed.verifyAtISO, identityDomain: identityDomain,
                    presentationDomain: presentationDomain, admission: admission, status: status)
    }

    // MARK: - Deciding, as every implementation must

    static func admissionVerdict(_ row: AdmissionRow, file: File) async -> String {
        let accepts = row.verifierAccepts
        do {
            _ = try await EntityLinkAdmission.verify(
                credential: row.credential, presentation: row.presentation, issuer: row.issuer,
                owner: IdentityLinkProtocolService.identity(from: row.owner), identityDomain: file.identityDomain,
                policy: EntityLinkAdmissionPolicy(
                    presentationChallenge: row.challenge, presentationDomain: file.presentationDomain,
                    requireFreshAuthEvidence: row.requireFreshAuthEvidence, freshAuthVerifier: { _, _, _ in accepts }),
                registry: IdentityLinkRegistry(), now: Fixed.rfc3339(file.verifyAt))
            return "admitted"
        } catch let error as EntityLinkAdmissionError {
            return error.code
        } catch {
            return "unexpected: \(error)"
        }
    }

    static func statusVerdict(_ row: StatusRow) async -> String {
        let now = Fixed.rfc3339(row.now)
        let host = IdentityLinkRegistry()
        await host.bindOwnerKey(ownerUUID: row.ownerKey.uuid, descriptor: row.ownerKey)
        do {
            try await host.acceptStatus(ownerUUID: row.ownerKey.uuid, envelope: row.envelope, now: now)
        } catch let error as EntityLinkStatusError {
            return error.code
        } catch {
            return "unexpected: \(error)"
        }
        let record = IdentityLinkRecord(
            linkID: EntityLinkAdmission.linkID(forCredentialID: row.credentialID),
            entityBinding: EntityBindingDescriptor(
                mode: .localEntityAnchor, entityAnchorReference: "cell:///EntityAnchor", audience: "staging.haven.digipomps.org"),
            linkedIdentity: Fixed.bob.descriptor, approvedDomains: [identityDomain], approvedIdentityContexts: ["default"],
            approvedScopes: [IdentityLinkScope.sameEntity], issuerIdentityUUID: row.ownerKey.uuid, issuerType: .existingDevice,
            status: .active, linkedAt: row.now)
        switch await host.standing(of: record, ownerUUID: row.ownerKey.uuid, now: now) {
        case .onFreshList: return "on_fresh_list"
        case .notOnList: return "not_on_list"
        case .noFreshList: return "no_fresh_list"
        case .madeHere: return "made_here"
        }
    }

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        return encoder
    }

    // MARK: - Tests

    /// What Swift builds today gets the verdict written in each row.
    func testEveryBuiltRowGetsTheVerdictItNames() async throws {
        let file = try await Self.build()
        XCTAssertEqual(file.admission.count, 13)
        XCTAssertEqual(file.status.count, 9)
        for row in file.admission {
            let verdict = await Self.admissionVerdict(row, file: file)
            XCTAssertEqual(verdict, row.expect, row.id)
        }
        for row in file.status {
            let verdict = await Self.statusVerdict(row)
            XCTAssertEqual(verdict, row.expect, row.id)
        }
    }

    /// The committed file, the one Python and Go read, gets the same verdicts from Swift.
    func testTheCommittedFileGetsTheSameVerdicts() async throws {
        let data = try Data(contentsOf: Self.fixtureURL)
        let file = try JSONDecoder().decode(File.self, from: data)
        XCTAssertEqual(file.version, 1)
        XCTAssertFalse(file.admission.isEmpty)
        XCTAssertFalse(file.status.isEmpty)
        var lines: [String] = []
        for row in file.admission {
            let verdict = await Self.admissionVerdict(row, file: file)
            XCTAssertEqual(verdict, row.expect, row.id)
            lines.append("\(row.id)=\(verdict)")
        }
        for row in file.status {
            let verdict = await Self.statusVerdict(row)
            XCTAssertEqual(verdict, row.expect, row.id)
            lines.append("\(row.id)=\(verdict)")
        }
        print("ENTITY-EXTENSION parity-fixtures swift: \(lines.count) rows\n" + lines.joined(separator: "\n"))
    }

    func testWriteFixtures() async throws {
        guard ProcessInfo.processInfo.environment["HAVEN_WRITE_LINK_FIXTURES"] == "1" else {
            throw XCTSkip("Set HAVEN_WRITE_LINK_FIXTURES=1 to regenerate fixtures/entity-link/v1.")
        }
        let file = try await Self.build()
        try FileManager.default.createDirectory(at: Self.fixtureURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.encoder().encode(file).write(to: Self.fixtureURL)
    }
}
