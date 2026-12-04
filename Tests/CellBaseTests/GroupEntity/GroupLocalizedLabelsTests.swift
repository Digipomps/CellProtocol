// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
import HavenCoreSchemas
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import CellBaseTestSupport
@_spi(Testing) @_spi(CellRuntimeRecovery) @testable import CellBase

// test.ge.localized-labels (Swift part), iteration 6, I6-3.
// purpose://candidate.informasjonssystemer-gruppeentitet.localized-labels
// purpose://candidate.informasjonssystemer-gruppeentitet.approve
//
//   the shipped labels are the fixture file, byte for byte  testTheShippedLabelsAreTheFixtureFileByteForByte
//   every label CellBase uses exists in nb-NO and en-US     testEveryLabelCellBaseUsesIsInBothLanguages
//   the same state in nb-NO and en-US                       testTheSameSummaryInTwoLanguages, testTheGroupShowsLabelsInItsLanguage
//   a missing language falls back and is reported          testAMissingLanguageFallsBackInOrderAndIsReported
//   the fallback does not depend on key order              testTheFallbackDoesNotDependOnKeyOrder
//   no label anywhere: placeholder with fingerprint        testNoLabelShowsAPlaceholderNeverTheID
//   a new translation changes no hash                      testANewTranslationChangesNoHash
//   labels are unique per language                         testLabelsAreUniquePerLanguage
//   a new key with a role change is named                  testAMemberWhoseRolesAndKeyChangeIsNamedAsChanged
//   the approver sees the group's own summary              testTheChallengeShowsTheSummaryAsTheGroupNamesIt
//   adding only a moderator is not an empty summary        testAnAmendmentThatOnlyAddsAModeratorSaysSo
//   the operator's table cannot rename what is approved    testTheOperatorTableCannotNameWhatAnApproverSees
//   no raw id is shown as a name                           testNoSurfaceShowsARawIDAsAName
//   no Norwegian sentence in CellBase code                 testNoNorwegianSentenceIsWrittenInTheGroupCode
final class GroupLocalizedLabelsTests: GroupEntityCellTestCase {

    private static var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
    }

    private let labels = GroupLabels.shipped

    // MARK: Data

    func testTheShippedLabelsAreTheFixtureFileByteForByte() throws {
        let file = try Data(contentsOf: Self.repositoryRoot.appendingPathComponent("fixtures/interop/v1/group-labels.v1.json"))
        XCTAssertEqual(GroupLabels.shippedJSON, file,
                       "GroupLabelsData.swift is out of date: run Scripts/generate-group-labels.py")
        // It is the localization catalogue envelope, and CellBase reads it.
        let catalog = try JSONDecoder().decode(LocalizationCatalog.self, from: file)
        XCTAssertEqual(catalog.schema, "haven.localization-catalog.v1")
        XCTAssertEqual(catalog.namespace, GroupLabels.namespace)
        XCTAssertEqual(try GroupLabels(json: file).messages, labels.messages)
        XCTAssertFalse(labels.messages.isEmpty)
    }

    func testEveryLabelCellBaseUsesIsInBothLanguages() throws {
        var keys = ["action.*", "action.unknown", "template.unknown", "role.owner", "role.moderator", "role.member",
                    "role.unknown", "admitted-via.unknown", "label.placeholder", "identity.short", "credential.short",
                    "separator.list", "format.date", "summary.reference", "summary.unknown", "summary.credential"]
        keys += (OrganizationActionClass.roleActions + OrganizationActionClass.membershipActions
                 + [OrganizationActionClass.policyAmend]).map { "action." + $0 }
        keys += OwnershipAgreement.templates.map { "template." + $0.templateID }
        keys += OrganizationRoleCredential.AdmissionRoute.allCases.map { "admitted-via." + $0.rawValue }
        keys += OrganizationSummary.Code.allCases.map(\.rawValue)
        keys += ["summary.role-issue-cohort", "summary.member-admit", "summary.member-admit-cohort",
                 "summary.policy.role-granted", "summary.policy.role-withdrawn", "summary.policy.members-changed",
                 "summary.policy.membership-rule-added", "summary.policy.membership-rule-removed",
                 "summary.policy.membership-rule-changed", "summary.policy.rules-changed",
                 "summary.policy.amendment-rule", "summary.policy.owner-role", "summary.policy.member-role",
                 "summary.policy.member-role-removed", "summary.policy.template", "summary.policy.roles-added",
                 "summary.policy.roles-removed", "summary.catalogue-relabel"]
        for key in keys {
            let values = try XCTUnwrap(labels.messages[key], key)
            for locale in LocalizationDefaults.defaultRequiredLocales {
                let text = try XCTUnwrap(values[locale], "\(key) has no \(locale)")
                XCTAssertFalse(text.isEmpty, "\(key) \(locale)")
                XCTAssertEqual(labels.message(key, locale: locale)?.isGap, false, "\(key) \(locale)")
            }
            // Both languages use the same placeholders.
            let names = values.mapValues { Set(Self.placeholders($0)) }
            XCTAssertEqual(names["nb-NO"], names["en-US"], key)
        }
        // Classes that share a name say the same.
        XCTAssertEqual(labels.actionName(OrganizationActionClass.roleIssue, locale: "nb-NO"),
                       labels.actionName(OrganizationActionClass.roleRevoke, locale: "nb-NO"))
        XCTAssertEqual(labels.actionName(OrganizationActionClass.membershipAdmit, locale: "en-US"),
                       labels.actionName(OrganizationActionClass.membershipRevoke, locale: "en-US"))
        XCTAssertEqual(labels.templateName(OwnershipAgreement.rolesOneGovernanceAll.templateID, locale: "nb-NO").text,
                       "Én eier gir roller, alle endrer policy")
    }

    private static func placeholders(_ text: String) -> [String] {
        var out: [String] = []
        var rest = Substring(text)
        while let open = rest.firstIndex(of: "{"), let close = rest[open...].firstIndex(of: "}") {
            out.append(String(rest[rest.index(after: open)..<close]))
            rest = rest[rest.index(after: close)...]
        }
        return out
    }

    // MARK: Languages

    private var catalogue: GroupRoleCatalogue { FixtureGroup.roles }

    func testTheSameSummaryInTwoLanguages() throws {
        let parties = try makeIdentities()
        let claim = try OrganizationRoleCredential.unsigned(
            organizationAnchorID: FixtureGroup.anchorID, credentialType: "InformasjonssystemerRoleCredential",
            custodian: parties.custodian, subject: parties.subject, role: TestRole.researcher, cohort: "H2026",
            validUntil: "2027-06-30T21:59:59Z", policyHash: Data(repeating: 1, count: 32),
            issuedAt: Date(timeIntervalSince1970: 1_790_000_000), memberRoleID: nil)
        let summary = OrganizationRoleCredential.summary(of: claim, displayName: "Informasjonssystemer")
        // What is signed is the code and the ids: no label in any language.
        for word in ["Forsker", "Researcher", "Student", "gir", "gives"] {
            XCTAssertFalse(summary.contains(word), "\(word) in \(summary)")
        }
        let decoded = try XCTUnwrap(OrganizationSummary.decode(summary))
        XCTAssertEqual(decoded.code, OrganizationSummary.Code.roleIssue.rawValue)
        XCTAssertEqual(decoded.text("role"), TestRole.researcher)

        let holder = try XCTUnwrap(decoded.text("holder"))
        func shown(_ locale: String) -> GroupSummaryText {
            labels.render(summary, context: GroupSummaryContext(
                locale: locale, catalogue: catalogue, names: [holder: "Sara Nilsen"], timeZoneID: "Europe/Oslo"))
        }
        let norwegian = shown("nb-NO")
        let english = shown("en-US")
        // An approver is told which identity the name is.
        let suffix = holder.suffix(4)
        XCTAssertEqual(norwegian.text,
                       "Informasjonssystemer gir rollen «Forsker» til Sara Nilsen (identitet …\(suffix)) i kullet H2026, gyldig til 30.06.2027.")
        XCTAssertEqual(english.text,
                       "Informasjonssystemer gives the role “Researcher” to Sara Nilsen (identity …\(suffix)) in the cohort H2026, valid until 2027-06-30.")
        // A journal line names the holder only.
        let journal = labels.render(summary, context: GroupSummaryContext(
            locale: "nb-NO", catalogue: catalogue, names: [holder: "Sara Nilsen"], timeZoneID: "Europe/Oslo", journal: true))
        XCTAssertEqual(journal.text,
                       "Informasjonssystemer gir rollen «Forsker» til Sara Nilsen i kullet H2026, gyldig til 30.06.2027.")
        XCTAssertEqual(norwegian.gaps, [])
        XCTAssertEqual(english.gaps, [])
        // One summary, one fingerprint, whatever the language.
        XCTAssertEqual(norwegian.fingerprint, english.fingerprint)
        XCTAssertEqual(norwegian.fingerprint, GroupLabels.fingerprint(summary))
        XCTAssertEqual(norwegian.display, norwegian.text + " Ref. \(norwegian.fingerprint).")
        XCTAssertNotNil(norwegian.fingerprint.range(of: "^[0-9a-f]{4}\u{00B7}[0-9a-f]{2}$", options: .regularExpression))
        // And so one proposal hash: the proposal carries the summary, not a
        // text in a language.
        let proposal = OrganizationActionProposal(
            organizationAnchorID: FixtureGroup.anchorID, policyHash: Data(repeating: 1, count: 32),
            actionClass: OrganizationActionClass.roleIssue,
            payloadHash: try OrganizationRoleCredential.payloadHash(of: claim), payloadSummary: summary,
            audience: FixtureGroup.anchorID, createdAt: "2026-12-03T00:00:00Z", expiresAt: "2026-12-10T00:00:00Z",
            nonce: Data(repeating: 2, count: 16), proposer: parties.custodian)
        let before = try proposal.proposalHash()
        _ = shown("nb-NO")
        _ = shown("en-US")
        XCTAssertEqual(try proposal.proposalHash(), before)
    }

    private func makeIdentities() throws -> (custodian: IdentityPublicKeyDescriptor, subject: IdentityPublicKeyDescriptor) {
        func key(_ seed: UInt8, _ uuid: String) -> IdentityPublicKeyDescriptor {
            let raw = Data(repeating: seed, count: 32)
            let privateKey = try! Curve25519.Signing.PrivateKey(rawRepresentation: raw)
            return IdentityPublicKeyDescriptor(uuid: uuid, publicKey: privateKey.publicKey.rawRepresentation,
                                               algorithm: .EdDSA, curveType: .Curve25519)
        }
        return (key(3, "0D9A0000-0000-4000-8000-0000000000C1"), key(4, "0D9A0000-0000-4000-8000-0000000000D1"))
    }

    func testAMissingLanguageFallsBackInOrderAndIsReported() {
        // Only English: asked for Norwegian, English is shown and reported.
        let english = GroupRoleCatalogue.closed([GroupRole(id: TestRole.student, labels: ["en-US": "Student (en)"])])
        let shown = labels.roleName(TestRole.student, catalogue: english, locale: "nb-NO")
        XCTAssertEqual(shown.text, "Student (en)")
        XCTAssertEqual(shown.gap, GroupLabelGap(kind: .role, id: TestRole.student, locale: "nb-NO", shownLocale: "en-US"))
        // The base language comes before the fallback order.
        let both = GroupRoleCatalogue.closed([GroupRole(id: TestRole.student, labels: ["nb": "Student (nb)", "en-US": "Student (en)"])])
        XCTAssertEqual(labels.roleName(TestRole.student, catalogue: both, locale: "nb-NO").text, "Student (nb)")
        // A language no label has follows the fallback order: nb-NO first.
        let full = labels.roleName(TestRole.researcher, catalogue: catalogue, locale: "de-DE")
        XCTAssertEqual(full.text, "Forsker")
        XCTAssertEqual(full.gap?.shownLocale, "nb-NO")
        // The language asked for gives no gap.
        XCTAssertNil(labels.roleName(TestRole.researcher, catalogue: catalogue, locale: "en-US").gap)
        // CellBase's own labels fall back the same way.
        let action = labels.actionName(OrganizationActionClass.policyAmend, locale: "sv-SE")
        XCTAssertEqual(action.text, "Endre policy eller eiere")
        XCTAssertEqual(action.gap?.kind, .action)
        XCTAssertEqual(action.gap?.shownLocale, "nb-NO")
    }

    func testTheFallbackDoesNotDependOnKeyOrder() {
        // Two keys that are one locale once trimmed: the first in sorted
        // order wins, however the dictionary was built.
        var forward: [String: String] = [:]
        forward["nb-NO"] = "A"
        forward[" nb-NO"] = "B"
        var backward: [String: String] = [:]
        backward[" nb-NO"] = "B"
        backward["nb-NO"] = "A"
        for values in [forward, backward] {
            for _ in 0..<20 {
                let resolved = LocalizationDefaults.resolveText(values: values, requestedLocale: "nb-NO")
                XCTAssertEqual(resolved?.value, "B")
                XCTAssertEqual(resolved?.resolvedLocale, "nb-NO")
            }
        }
        // Which locale is chosen is as before.
        XCTAssertEqual(LocalizationDefaults.resolveText(values: ["en-US": "E", "nb-NO": "N"], requestedLocale: "en-US")?.value, "E")
        XCTAssertEqual(LocalizationDefaults.resolveText(values: ["en-US": "E", "nb-NO": "N"], requestedLocale: "fr")?.value, "N")
        XCTAssertEqual(LocalizationDefaults.resolveText(values: ["fr": "F", "de": "D"], requestedLocale: "sv")?.value, "D")
    }

    func testNoLabelShowsAPlaceholderNeverTheID() {
        let fingerprint = GroupLabels.fingerprint(TestRole.alumnus)
        for locale in ["nb-NO", "en-US"] {
            // Not in the catalogue, and no place in a policy.
            let shown = labels.roleName(TestRole.alumnus, catalogue: catalogue, locale: locale)
            XCTAssertFalse(shown.text.contains(TestRole.alumnus), shown.text)
            XCTAssertTrue(shown.text.contains(fingerprint), shown.text)
            XCTAssertEqual(shown.gap, GroupLabelGap(kind: .role, id: TestRole.alumnus, locale: locale, shownLocale: nil))
            // An open catalogue labels nothing.
            XCTAssertNotNil(labels.roleName(TestRole.student, catalogue: .open, locale: locale).gap)
        }
        XCTAssertEqual(labels.roleName(TestRole.alumnus, catalogue: catalogue, locale: "nb-NO").text, "Ukjent rolle (\(fingerprint))")
        XCTAssertEqual(labels.roleName(TestRole.alumnus, catalogue: catalogue, locale: "en-US").text, "Unknown role (\(fingerprint))")
        // A template or action class with no name is a placeholder too.
        XCTAssertEqual(labels.templateName("zzzzzzzzzzzz", locale: "en-US").text,
                       "Unknown agreement (\(GroupLabels.fingerprint("zzzzzzzzzzzz")))")
        XCTAssertFalse(labels.actionName("contract.sign", locale: "nb-NO").text.contains("contract.sign"))
        // A role with no catalogue label is named by its place in the policy,
        // read from the policy's fields.
        let policy = try? GovernancePolicy.ownerGroup(
            policyID: FixtureGroup.anchorID, owners: [descriptorStub()], agreement: .rolesOneGovernanceAll,
            ownerRoleID: TestRole.owner, moderatorRoleID: TestRole.moderator, memberRoleID: TestRole.member,
            validFrom: "2026-12-01T00:00:00Z", admitsMembers: true)
        XCTAssertNotNil(policy)
        XCTAssertEqual(labels.roleName(TestRole.owner.rawValue, catalogue: catalogue, policy: policy, locale: "nb-NO").text, "Eier")
        XCTAssertEqual(labels.roleName(TestRole.moderator.rawValue, catalogue: catalogue, policy: policy, locale: "en-US").text, "Moderator")
        XCTAssertEqual(labels.roleName(TestRole.member.rawValue, catalogue: catalogue, policy: policy, locale: "nb-NO").text, "Medlem")
        // A summary that is not a code is never shown as given.
        let legacy = labels.render("Gruppa gir rollen «student» til Ada.",
                                   context: GroupSummaryContext(locale: "nb-NO", catalogue: catalogue))
        XCTAssertNil(legacy.code)
        XCTAssertFalse(legacy.display.contains("student"))
        XCTAssertEqual(legacy.gaps.first?.kind, .message)
    }

    private func descriptorStub() -> IdentityPublicKeyDescriptor {
        IdentityPublicKeyDescriptor(uuid: "0D9A0000-0000-4000-8000-0000000000E1",
                                    publicKey: Data(repeating: 9, count: 32), algorithm: .EdDSA, curveType: .Curve25519)
    }

    func testLabelsAreUniquePerLanguage() {
        let clash = GroupRoleCatalogue.closed([
            GroupRole(id: TestRole.student, labels: ["nb-NO": "Student", "en-US": "Student"]),
            GroupRole(id: TestRole.researcher, labels: ["nb-NO": "student", "en-US": "Researcher"]),
        ])
        XCTAssertThrowsError(try clash.validate()) { error in
            XCTAssertEqual(error as? GroupDefinitionError, .duplicateRoleLabel)
        }
        // Uniqueness is on what is shown, through the fallback order, not
        // on the raw key: each of these shows two roles as "Student" in
        // some language a reader can ask for.
        let shownTheSame: [(String, [GroupRole])] = [
            ("base language", [
                GroupRole(id: TestRole.student, labels: ["nb-NO": "Student"]),
                GroupRole(id: TestRole.researcher, labels: ["nb": "Student", "en-US": "Pupil"]),
            ]),
            ("key case", [
                GroupRole(id: TestRole.student, labels: ["nb-NO": "Student"]),
                GroupRole(id: TestRole.researcher, labels: ["NB-NO": "Student"]),
            ]),
            ("fallback language", [
                GroupRole(id: TestRole.student, labels: ["nb-NO": "Student"]),
                GroupRole(id: TestRole.researcher, labels: ["en-US": "Student"]),
            ]),
        ]
        for (what, roles) in shownTheSame {
            XCTAssertThrowsError(try GroupRoleCatalogue.closed(roles).validate(), what) { error in
                XCTAssertEqual(error as? GroupDefinitionError, .duplicateRoleLabel, what)
            }
        }
        // The same word in two languages of one role is one role's labels.
        let oneRole = GroupRoleCatalogue.closed([
            GroupRole(id: TestRole.student, labels: ["nb-NO": "Student", "en-US": "Student"]),
            GroupRole(id: TestRole.researcher, labels: ["nb-NO": "Forsker", "en-US": "Researcher"]),
        ])
        XCTAssertNoThrow(try oneRole.validate())
        // A role with a bad label and a label another role has: the bad
        // label decides, on every run (every label is checked first).
        let both = GroupRoleCatalogue.closed([
            GroupRole(id: TestRole.student, labels: ["nb-NO": "Student"]),
            GroupRole(id: TestRole.researcher, labels: ["nb-NO": "Student", "en-US": " x"]),
        ])
        for _ in 0..<20 {
            XCTAssertThrowsError(try both.validate()) { error in
                XCTAssertEqual(error as? GroupDefinitionError, .invalidRoleCatalogue)
            }
        }
    }

    func testAMemberWhoseRolesAndKeyChangeIsNamedAsChanged() throws {
        let owner = descriptorStub()
        let mona = IdentityPublicKeyDescriptor(uuid: "0D9A0000-0000-4000-8000-0000000000F1", displayName: "Mona",
                                               publicKey: Data(repeating: 8, count: 32), algorithm: .EdDSA, curveType: .Curve25519)
        var rekeyed = mona
        rekeyed.publicKey = Data(repeating: 10, count: 32)
        let current = try GovernancePolicy.ownerGroup(
            policyID: FixtureGroup.anchorID, owners: [owner, mona], agreement: .rolesOneGovernanceAll,
            ownerRoleID: TestRole.owner, moderatorRoleID: TestRole.moderator, memberRoleID: TestRole.member,
            validFrom: "2026-12-01T00:00:00Z", admitsMembers: true)
        let next = try GovernancePolicy.ownerGroup(
            policyID: FixtureGroup.anchorID, version: 2, previousPolicyHash: try current.policyHash(),
            owners: [owner], agreement: .rolesOneGovernanceAll,
            ownerRoleID: TestRole.owner, moderatorRoleID: TestRole.moderator, memberRoleID: TestRole.member,
            validFrom: "2026-12-01T00:00:00Z", moderators: [rekeyed], admitsMembers: true)
        let summary = try XCTUnwrap(OrganizationSummary.decode(GovernancePolicyAmendment.summary(replacing: current, with: next)))
        XCTAssertEqual(summary.list("granted"), ["\(TestRole.moderator.rawValue) \(mona.uuid)"])
        XCTAssertEqual(summary.list("withdrawn"), ["\(TestRole.owner.rawValue) \(mona.uuid)"])
        // The new key is named on its own, not hidden behind the role change.
        XCTAssertEqual(summary.list("membersChanged"), [mona.uuid])
        let shown = labels.render(summary.encoded(), context: GroupSummaryContext(
            locale: "nb-NO", catalogue: catalogue, policy: current, nextPolicy: next, names: [mona.uuid: "Mona"]))
        // Named by the suffix of the key the policy in force has for her.
        let suffix = GroupLabels.identitySuffix(of: mona)
        XCTAssertNotEqual(suffix, "00F1")
        XCTAssertTrue(shown.text.contains("Vilkårene for Mona (identitet …\(suffix)) endres."), shown.text)
    }

    // MARK: Hashes

    func testANewTranslationChangesNoHash() async throws {
        let parties = try await makeParties(founderNames: ["kjetil"])
        let draft = try makeDraft(parties)
        let first = try GroupDefinition(validating: draft)
        var translated = draft
        guard case .closed(let roles) = draft.initialRoles else { return XCTFail("closed catalogue expected") }
        translated.initialRoles = .closed(roles.map { role in
            var labels = role.labels
            labels["se-NO"] = "Sámi \(role.id.prefix(3))"
            labels["nb-NO"] = (labels["nb-NO"] ?? "") + " (ny)"
            return GroupRole(id: role.id, labels: labels)
        })
        translated.locale = "se-NO"
        let second = try GroupDefinition(validating: translated)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(try first.definitionHash(), try second.definitionHash())
        XCTAssertEqual(try first.expectedSealHash(), try second.expectedSealHash())
        XCTAssertEqual(try first.initialPolicy().policyHash(), try second.initialPolicy().policyHash())
        // The summary the vault builds takes no label and no language.
        let next = try GovernancePolicy.ownerGroup(
            policyID: first.anchor.id, version: 2, previousPolicyHash: try first.initialPolicy().policyHash(),
            owners: first.founders + [descriptorStub()], agreement: .rolesOneGovernanceAll,
            ownerRoleID: OrganizationRole(rawValue: first.ownerRoleID), validFrom: "2026-12-02T00:00:00Z")
        let summary = GovernancePolicyAmendment.summary(replacing: try first.initialPolicy(), with: next)
        XCTAssertEqual(summary, GovernancePolicyAmendment.summary(replacing: try second.initialPolicy(), with: next))
    }

    func testAnAmendmentThatOnlyAddsAModeratorSaysSo() throws {
        let owner = descriptorStub()
        let moderator = IdentityPublicKeyDescriptor(uuid: "0D9A0000-0000-4000-8000-0000000000F1", displayName: "Mona",
                                                    publicKey: Data(repeating: 8, count: 32), algorithm: .EdDSA, curveType: .Curve25519)
        let current = try GovernancePolicy.ownerGroup(
            policyID: FixtureGroup.anchorID, owners: [owner], agreement: .rolesOneGovernanceAll,
            ownerRoleID: TestRole.owner, moderatorRoleID: TestRole.moderator, memberRoleID: TestRole.member,
            validFrom: "2026-12-01T00:00:00Z", admitsMembers: true)
        let next = try GovernancePolicy.ownerGroup(
            policyID: FixtureGroup.anchorID, version: 2, previousPolicyHash: try current.policyHash(),
            owners: [owner], agreement: .rolesOneGovernanceAll,
            ownerRoleID: TestRole.owner, moderatorRoleID: TestRole.moderator, memberRoleID: TestRole.member,
            validFrom: "2026-12-01T00:00:00Z", moderators: [moderator], admitsMembers: true)
        let summary = try XCTUnwrap(OrganizationSummary.decode(GovernancePolicyAmendment.summary(replacing: current, with: next)))
        XCTAssertEqual(summary.list("granted"), ["\(TestRole.moderator.rawValue) \(moderator.uuid)"])
        XCTAssertEqual(summary.list("withdrawn"), [])
        let shown = labels.render(summary.encoded(), context: GroupSummaryContext(
            locale: "nb-NO", catalogue: catalogue, policy: current, nextPolicy: next, names: [moderator.uuid: "Mona"]))
        // Mona is named by the suffix of her key's did:key, not of her uuid:
        // the suffix a role summary, which names a holder by DID, shows too.
        let mona = GroupLabels.identitySuffix(of: moderator)
        XCTAssertEqual(mona, String(try IdentityLinkProtocolService.identity(from: moderator).did().suffix(4)))
        XCTAssertNotEqual(mona, "00F1")
        // Who gets a role first, from the day the proposed policy says,
        // then which version becomes which.
        XCTAssertEqual(shown.text, "Mona (identitet …\(mona)) får rollen «Moderator» fra 01.12.2026. Policy v1 blir v2.")
        let today = labels.render(summary.encoded(), context: GroupSummaryContext(
            locale: "nb-NO", catalogue: catalogue, policy: current, nextPolicy: next, names: [moderator.uuid: "Mona"],
            now: "2026-12-01T15:00:00Z"))
        XCTAssertEqual(today.text, "Mona (identitet …\(mona)) får rollen «Moderator» fra i dag. Policy v1 blir v2.")
        XCTAssertEqual(today.fingerprint, shown.fingerprint, "the day it is read changes nothing signed")
        // Read days after it was proposed: nobody gets a role before the
        // vault signs it, so a validFrom already past is not said as that
        // day, but as the day it is read (the later of the two).
        let later = labels.render(summary.encoded(), context: GroupSummaryContext(
            locale: "nb-NO", catalogue: catalogue, policy: current, nextPolicy: next, names: [moderator.uuid: "Mona"],
            timeZoneID: "Europe/Oslo", now: "2026-12-03T08:11:00Z"))
        XCTAssertEqual(later.text, "Mona (identitet …\(mona)) får rollen «Moderator» fra i dag. Policy v1 blir v2.")
        XCTAssertFalse(later.text.contains("01.12.2026"), later.text)
        XCTAssertEqual(later.fingerprint, shown.fingerprint)
        let journal = labels.render(summary.encoded(), context: GroupSummaryContext(
            locale: "nb-NO", catalogue: catalogue, policy: current, nextPolicy: next, names: [moderator.uuid: "Mona"],
            journal: true))
        XCTAssertEqual(journal.text, "Mona får rollen «Moderator».")
        // Every other change is said too: a membership rule, the member
        // role, the template, an owner.
        let plain = try GovernancePolicy.ownerGroup(
            policyID: FixtureGroup.anchorID, owners: [owner], agreement: .rolesOneGovernanceAll,
            ownerRoleID: TestRole.owner, validFrom: "2026-12-01T00:00:00Z")
        var wider = try GovernancePolicy.ownerGroup(
            policyID: FixtureGroup.anchorID, version: 2, previousPolicyHash: try plain.policyHash(),
            owners: [owner, moderator], agreement: .allTwo,
            ownerRoleID: TestRole.owner, moderatorRoleID: TestRole.moderator, memberRoleID: TestRole.member,
            evidence: [PolicyEvidenceReference(kind: OwnershipAgreement.evidenceKind, reference: OwnershipAgreement.allTwo.templateID)],
            validFrom: "2026-12-01T00:00:00Z", admitsMembers: true)
        wider.amendmentRuleID = OwnershipAgreement.governanceRuleID
        let all = try XCTUnwrap(OrganizationSummary.decode(GovernancePolicyAmendment.summary(replacing: plain, with: wider)))
        XCTAssertEqual(all.text("membershipRule"), "added")
        XCTAssertEqual(all.text("memberRoleID"), TestRole.member.rawValue)
        XCTAssertEqual(all.text("template"), OwnershipAgreement.allTwo.templateID)
        XCTAssertEqual(all.list("rolesAdded"), [TestRole.member.rawValue, TestRole.moderator.rawValue].sorted())
        XCTAssertTrue(all.list("granted").contains("\(TestRole.owner.rawValue) \(moderator.uuid)"))
        XCTAssertFalse(all.list("actions").isEmpty)
        let english = labels.render(all.encoded(), context: GroupSummaryContext(
            locale: "en-US", catalogue: catalogue, policy: plain, nextPolicy: wider, names: [moderator.uuid: "Mona"]))
        for part in ["Policy v1 becomes v2.",
                     "Mona (identity …\(GroupLabels.identitySuffix(of: moderator))) gets the role “Owner” from 2026-12-01.",
                     "Adds a rule for admitting members.",
                     "The member role becomes “Member”.", "Ownership agreement: Everything needs two owners."] {
            XCTAssertTrue(english.text.contains(part), "\(part) not in \(english.text)")
        }
        XCTAssertEqual(english.gaps, [])
    }

    // MARK: The group cell

    func testTheGroupShowsLabelsInItsLanguage() async throws {
        let stage = try await makeGroupStage()
        XCTAssertEqual(stage.definition.locale, "nb-NO")
        let ada = try await identity("student:ada")
        _ = try await issueRoleThroughTheGroup(stage, to: ada, role: TestRole.researcher)
        let state = try await groupState(stage.group, as: stage.founder)
        XCTAssertEqual(state["locale"], .string("nb-NO"))
        XCTAssertEqual(state["labelGaps"], .list([]))
        let roles = rows(state[GroupState.roles])
        XCTAssertEqual(roles.count, 1)
        guard case .string(let detail)? = roles.first?["detail"] else { return XCTFail("no detail") }
        XCTAssertTrue(detail.hasPrefix("Forsker · "), detail)
        // One row per action-class name, from CellBase's labels.
        let agreement = rows(state[GroupState.agreement]).compactMap { row -> String? in
            if case .string(let action)? = row["action"] { return action }
            return nil
        }
        XCTAssertEqual(agreement, ["Gi eller trekke rolle", "Endre policy eller eiere"])
        let templates = rows(state[GroupState.agreementTemplates]).compactMap { row -> String? in
            if case .string(let label)? = row["label"] { return label }
            return nil
        }
        XCTAssertEqual(templates, OwnershipAgreement.templates.map { labels.templateName($0.templateID, locale: "nb-NO").text })
        XCTAssertEqual(templates.first, "Én eier gir roller, alle endrer policy")
        // The journal says what the vault signed, in the group's language.
        let journal = rows(state[GroupState.journal]).compactMap { row -> String? in
            if case .string(let what)? = row["what"] { return what }
            return nil
        }
        XCTAssertTrue(journal.contains { $0.contains("Rollen «Forsker» gitt til") }, "\(journal)")
        XCTAssertTrue(journal.contains { $0.hasPrefix("Gruppa opprettet med policy v1") }, "\(journal)")

        // The same group in English shows English labels from the same data.
        let english = try await makeGroupStage(definition: { parties in
            var draft = try self.makeDraft(parties)
            draft.locale = "en-US"
            return try GroupDefinition(validating: draft)
        })
        _ = try await issueRoleThroughTheGroup(english, to: ada, role: TestRole.researcher)
        let englishState = try await groupState(english.group, as: english.founder)
        guard case .string(let englishDetail)? = rows(englishState[GroupState.roles]).first?["detail"] else {
            return XCTFail("no detail")
        }
        XCTAssertTrue(englishDetail.hasPrefix("Researcher · "), englishDetail)
        XCTAssertEqual(englishState["labelGaps"], .list([]))
    }

    /// The summary an approver is shown with the nonce, in their own
    /// language, named as the group names it: the owner role by its place in
    /// the policy, a relabelled role old and new.
    private func shownSummary(
        _ proposalID: String, as approver: Identity, in group: GroupEntityCell, locale: String
    ) async throws -> Object {
        let result = try await group.set(
            keypath: GroupEntityContract.proposalChallenge,
            value: .object([Proposal.proposalID: .string(proposalID), Proposal.decision: .string("approve"),
                            Proposal.locale: .string(locale)]),
            requester: approver)
        guard case .object(let object)? = result, case .object(let shown)? = object[Proposal.shownSummary] else {
            throw GroupEntityTestFailure(what: "proposal.challenge shows no summary: \(String(describing: result))")
        }
        return shown
    }

    func testTheChallengeShowsTheSummaryAsTheGroupNamesIt() async throws {
        let stage = try await makeGroupStage(founderNames: ["kjetil", "petter"])
        let (kjetil, petter) = (stage.founders[0], stage.founders[1])
        // An owner added: the owner role is not in the catalogue, and is
        // named by its place in the policy, in both languages.
        let sara = await identity("founder:sara", displayName: "Sara")
        let amend = try await createProposal(amendRequest(addOwner: try descriptor(sara)), in: stage.group, as: kjetil)
        let norwegian = try await shownSummary(amend.proposalID, as: petter, in: stage.group, locale: "nb-NO")
        XCTAssertEqual(norwegian["locale"], .string("nb-NO"))
        XCTAssertEqual(norwegian["gaps"], .list([]))
        guard case .string(let text)? = norwegian["text"] else { return XCTFail("no text") }
        // Sara is named with her identity, from the day the proposed
        // policy says: today.
        let saraSuffix = GroupLabels.identitySuffix(of: try descriptor(sara))
        XCTAssertTrue(text.contains("Sara (identitet …\(saraSuffix)) får rollen «Eier» fra i dag."), text)
        XCTAssertEqual(norwegian["fingerprint"], .string(GroupLabels.fingerprint(amend.proposal.payloadSummary)))
        let english = try await shownSummary(amend.proposalID, as: petter, in: stage.group, locale: "en-US")
        guard case .string(let englishText)? = english["text"] else { return XCTFail("no text") }
        XCTAssertTrue(englishText.contains("Sara (identity …\(saraSuffix)) gets the role “Owner” from today."), englishText)
        XCTAssertEqual(english["gaps"], .list([]))
        // What the state shows for the proposal is the same text.
        let state = try await groupState(stage.group, as: kjetil)
        let row = try XCTUnwrap(rows(state[GroupState.proposals]).first { $0["id"] == .string(amend.proposalID) })
        guard case .string(let display)? = norwegian["display"] else { return XCTFail("no display") }
        XCTAssertEqual(row["summary"], .string("Sammendraget hvelvet har laget, vist på norsk: " + display))

        // Two labels swapped: the roles sentence alone would read as no
        // change, so each relabelled role is said, old and new.
        let swap = try await stage.group.set(
            keypath: GroupEntityContract.cataloguePropose,
            value: .object([
                "mode": .string("closed"),
                "roles": .list([
                    .object(["id": .string(TestRole.student),
                             "labels": .object(["nb-NO": .string("Veileder"), "en-US": .string("Supervisor")])]),
                    .object(["id": .string(TestRole.researcher),
                             "labels": .object(["nb-NO": .string("Forsker"), "en-US": .string("Researcher")])]),
                    .object(["id": .string(TestRole.supervisor),
                             "labels": .object(["nb-NO": .string("Student"), "en-US": .string("Student")])]),
                ]),
            ]),
            requester: kjetil)
        let catalogueProposal = try created(from: swap, "catalogue.propose")
        let relabel = try await shownSummary(catalogueProposal.proposalID, as: petter, in: stage.group, locale: "nb-NO")
        guard case .string(let relabelText)? = relabel["text"] else { return XCTFail("no text") }
        XCTAssertTrue(relabelText.contains("Rollen Student (\(GroupLabels.fingerprint(TestRole.student))) får navnet Veileder."), relabelText)
        XCTAssertTrue(relabelText.contains("Rollen Veileder (\(GroupLabels.fingerprint(TestRole.supervisor))) får navnet Student."), relabelText)
        XCTAssertFalse(relabelText.contains("Rollen Forsker"), relabelText)
        XCTAssertEqual(relabel["gaps"], .list([]))
        // A language tag that is not one is refused.
        await assertGroupError(.invalidPayload("locale_invalid"), "a bad locale") {
            try await self.shownSummary(amend.proposalID, as: petter, in: stage.group, locale: "nb_NO")
        }
    }

    func testTheOperatorTableCannotNameWhatAnApproverSees() async throws {
        // The codes that used to name templates, rules and actions are gone
        // from the table: a definition that words them is refused.
        let parties = try await makeParties(founderNames: ["kjetil"])
        for code in ["agreement.template.roles-one-governance-all", "rule.governance", "action.owner", "catalogue.summary"] {
            var object = definitionJSON(try groupDefinition(parties))
            var messages = object["messages"] as? [String: String] ?? [:]
            messages[code] = "Ufarlig endring"
            object["messages"] = messages
            try assertRefused(.invalidMessages(.unknownCode), object)
        }
        // What the approver is shown for a proposal is the CellBase text of
        // the signed summary, whatever the operator's table says around it.
        let stage = try await makeGroupStage()
        let ada = try await identity("student:ada")
        let created = try await createProposal(try roleRequest(subject: ada, role: TestRole.student), in: stage.group, as: stage.founder)
        let state = try await groupState(stage.group, as: stage.founder)
        let row = try XCTUnwrap(rows(state[GroupState.proposals]).first)
        let expected = labels.render(created.proposal.payloadSummary, context: GroupSummaryContext(
            locale: "nb-NO", catalogue: FixtureGroup.roles, policy: nil,
            names: [:], timeZoneID: stage.definition.timeZoneID))
        XCTAssertEqual(row["summaryFingerprint"], .string(expected.fingerprint))
        XCTAssertEqual(row["summaryCode"], .string(OrganizationSummary.Code.roleIssue.rawValue))
        guard case .string(let summary)? = row["summary"] else { return XCTFail("no summary") }
        XCTAssertTrue(summary.contains("gir rollen «Student»"), summary)
        XCTAssertTrue(summary.hasSuffix("Ref. \(expected.fingerprint)."), summary)
        XCTAssertEqual("Sammendraget hvelvet har laget, vist på norsk: " + created.summary, summary)
    }

    func testNoSurfaceShowsARawIDAsAName() async throws {
        let stage = try await makeGroupStage(founderNames: ["kjetil", "petter"])
        let ada = try await identity("student:ada")
        let petter = stage.founders[1]
        // A role given (both owners approve, as the template asks), a
        // revocation, an amendment and a catalogue change waiting.
        let issued = try await issueRoleThroughTheGroup(stage, to: ada, role: TestRole.supervisor, approvers: [stage.founder])
        _ = try await createProposal(revokeRequest([issued]), in: stage.group, as: stage.founder)
        _ = try await createProposal(amendRequest(templateID: OwnershipAgreement.allTwo.templateID), in: stage.group, as: petter)
        _ = try await stage.group.set(
            keypath: GroupEntityContract.cataloguePropose,
            value: .object([
                "mode": .string("closed"),
                "roles": .list([.object(["id": .string(TestRole.alumnus), "labels": .object(["nb-NO": .string("Alumn")])])]),
            ]),
            requester: stage.founder)
        let state = try await groupState(stage.group, as: stage.founder)
        var ids: Set<String> = [stage.definition.ownerRoleID, TestRole.alumnus, TestRole.moderator.rawValue,
                                TestRole.member.rawValue, OwnershipAgreement.rolesRuleID, OwnershipAgreement.governanceRuleID,
                                OwnershipAgreement.membershipRuleID]
        ids.formUnion(OwnershipAgreement.templates.map(\.templateID))
        if case .closed(let roles) = FixtureGroup.roles {
            ids.formUnion(roles.map(\.id))
        }
        let shown = Self.displayed(.object(state))
        XCTAssertFalse(shown.isEmpty)
        for text in shown {
            for id in ids {
                XCTAssertFalse(text.contains(id), "\(id) shown in \(text.debugDescription)")
            }
        }
        // The proposals name the roles by label.
        let summaries = rows(state[GroupState.proposals]).compactMap { row -> String? in
            if case .string(let summary)? = row["summary"] { return summary }
            return nil
        }
        XCTAssertEqual(summaries.count, 3)
        XCTAssertTrue(summaries.contains { $0.contains("«Veileder»") }, "\(summaries)")
        XCTAssertTrue(summaries.contains { $0.contains("Rollekatalog v1: Alumn.") }, "\(summaries)")
        XCTAssertTrue(summaries.contains { $0.contains("Eierskapsavtale: Alt krever to eiere.") }, "\(summaries)")
    }

    /// Every text a surface binds to as a name or a sentence. Ids, codes,
    /// hashes and times are fields of their own and are not shown as names.
    private static let displayKeys: Set<String> = [
        "label", "action", "requires", "detail", "summary", "what", "title", "rule", "name", "since",
        "status", "policyLabel", "rolesCount", "preview", "keyNote",
    ]

    private static func displayed(_ value: ValueType, key: String? = nil) -> [String] {
        switch value {
        case .string(let text):
            return key.map { displayKeys.contains($0) } == true ? [text] : []
        case .object(let object):
            return object.flatMap { displayed($0.value, key: $0.key) }
        case .list(let list):
            return list.flatMap { displayed($0, key: key) }
        default:
            return []
        }
    }

    // MARK: Code

    /// No sentence in Norwegian is written into the group entity's code:
    /// what a person reads is data (the operator's table, the catalogue,
    /// the labels file). Comments may quote Norwegian; code may not.
    func testNoNorwegianSentenceIsWrittenInTheGroupCode() throws {
        let root = Self.repositoryRoot.appendingPathComponent("Sources/CellBase/Organization")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" && $0.lastPathComponent != "GroupLabelsData.swift" }
        XCTAssertGreaterThan(files.count, 20)
        let words = ["gir rollen", "trekker tilbake", "statusliste", "Ny eier", "Fjernet eier", "Eierskapsavtale",
                     "godtatt", "gyldig til", "kullet", "rolle(r)"]
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for (number, line) in text.components(separatedBy: "\n").enumerated() {
                let code = line.trimmingCharacters(in: .whitespaces)
                guard code.hasPrefix("//") == false else { continue }
                let literal = code.components(separatedBy: "//").first ?? code
                let norwegianLetters = literal.unicodeScalars.contains { "æøåÆØÅ«»".unicodeScalars.contains($0) }
                XCTAssertFalse(norwegianLetters, "\(file.lastPathComponent):\(number + 1): \(code)")
                for word in words where literal.contains(word) {
                    XCTFail("\(file.lastPathComponent):\(number + 1): \(word) in \(code)")
                }
            }
        }
    }
}
