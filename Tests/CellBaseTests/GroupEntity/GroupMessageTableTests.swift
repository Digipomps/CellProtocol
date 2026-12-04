// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
@testable import CellBase

// Sentences and roles as data (design §3.3, §8).
//   neutral English table ships            testNeutralEnglishSaysEveryCode
//   a definition carries its own sentences testAGroupWordsItsOwnSentences
//   a table is validated                   testTableRefusesWhatACellCouldNotSay
//   a value is never a pattern             testValuesAreNotReadAsPatterns
//   catalogue wire format                  testRoleCatalogueWire, testRoleCatalogueValidates
final class GroupMessageTableTests: XCTestCase {

    func testNeutralEnglishSaysEveryCode() throws {
        let table = GroupMessageTable.neutralEnglish
        XCTAssertEqual(table, GroupMessageTable())
        XCTAssertTrue(table.sentences.isEmpty)
        XCTAssertEqual(Set(GroupMessageCode.allCases.map(\.rawValue)).count, GroupMessageCode.allCases.count)

        // The shipped sentences pass the check a definition's own must pass.
        let shipped = Dictionary(uniqueKeysWithValues: GroupMessageCode.allCases.map { ($0.rawValue, $0.neutralEnglish) })
        let asOverrides = try GroupMessageTable(validating: shipped)
        for code in GroupMessageCode.allCases {
            XCTAssertEqual(table.pattern(for: code), code.neutralEnglish)
            XCTAssertNotNil(code.rawValue.range(of: "^[a-z]+(-[a-z]+)*(\\.[a-z]+(-[a-z]+)*)+$", options: .regularExpression), code.rawValue)
            let values = Dictionary(uniqueKeysWithValues: code.placeholders.map { ($0, "<\($0)>") })
            let said = table.sentence(code, values)
            XCTAssertEqual(said, asOverrides.sentence(code, values))
            XCTAssertFalse(said.isEmpty, code.rawValue)
            XCTAssertFalse(said.contains("{"), "\(code.rawValue): \(said)")
            XCTAssertFalse(said.contains("}"), "\(code.rawValue): \(said)")
            // Every placeholder the code has is used by the shipped sentence.
            for name in code.placeholders {
                XCTAssertTrue(said.contains("<\(name)>"), "\(code.rawValue) does not use {\(name)}")
            }
        }

        XCTAssertEqual(table.sentence(.requiresCount, ["count": "4"]), "4 owners")
        XCTAssertEqual(table.sentence(.policyLabel, ["version": "2", "date": "2026-12-01"]), "Policy v2 · since 2026-12-01")
        XCTAssertEqual(table.sentence(.journalApproved, ["actor": "Ada", "summary": "Role: student"]), "Approved by Ada: Role: student")
        XCTAssertEqual(table.sentence(.keyNoteSoftware), "Test key: the group key is held in software on this node.")
        XCTAssertEqual(table.sentence(.dateFormat), "yyyy-MM-dd")
        XCTAssertEqual(table.sentence(.dayMonthTimeFormat), "MM-dd HH:mm")
        XCTAssertEqual(table.sentence(.roleStatusActive), "active")
        XCTAssertEqual(table.sentence(.roleStatusRevoked), "revoked")
        XCTAssertEqual(table.sentence(.rolesCountOne), "1 active")
        XCTAssertEqual(table.sentence(.rolesCountMany, ["count": "0"]), "0 active")
        XCTAssertEqual(
            table.sentence(.rolesCountWithRevoked, ["active": table.sentence(.rolesCountMany, ["count": "2"]), "count": "1"]),
            "2 active, 1 revoked")
        XCTAssertEqual(table.sentence(.detailSeparator), " · ")
        XCTAssertEqual(table.sentence(.nameSeparator), ", ")

        // Template names are not in the operator's table: they ship with
        // CellBase as labels, looked up by template id.
        for template in OwnershipAgreement.templates {
            let name = GroupLabels.shipped.templateName(template.templateID, locale: "en-US")
            XCTAssertNil(name.gap, template.templateID)
            XCTAssertFalse(name.text.isEmpty)
        }
    }

    func testARuleIsNamedByItsActionClassNotItsID() throws {
        // Rule ids mean nothing: none is a word, and none names a message.
        for id in [OwnershipAgreement.rolesRuleID, OwnershipAgreement.governanceRuleID,
                   OwnershipAgreement.membershipRuleID, GovernancePolicy.soleProprietorshipRuleID] {
            XCTAssertTrue(GroupIdentifier.isValid(id), id)
        }
        // What a surface calls what decides an action is the action class's
        // name, from the labels CellBase ships; the operator's table has no
        // code for it, and a definition that tries one is refused.
        let labels = GroupLabels.shipped
        XCTAssertEqual(labels.actionName(OrganizationActionClass.roleIssue, locale: "en-US").text, "Give or revoke a role")
        XCTAssertEqual(labels.actionName(OrganizationActionClass.roleRevoke, locale: "nb-NO").text, "Gi eller trekke rolle")
        XCTAssertEqual(labels.actionName(OrganizationActionClass.policyAmend, locale: "nb-NO").text, "Endre policy eller eiere")
        XCTAssertEqual(labels.actionName(OrganizationActionClass.membershipAdmit, locale: "en-US").text, "Admit or remove members")
        for notAClass in [OwnershipAgreement.rolesRuleID, "contract.sign"] {
            let name = labels.actionName(notAClass, locale: "en-US")
            XCTAssertNotNil(name.gap, notAClass)
            XCTAssertFalse(name.text.contains(notAClass), name.text)
        }
        for code in ["rule.roles", "rule.governance", "rule.membership", "agreement.template.all-two",
                     "action.role", "action.owner", "catalogue.summary"] {
            XCTAssertThrowsError(try GroupMessageTable(validating: [code: "x"]), code) { error in
                XCTAssertEqual(error as? GroupMessageTableError, .unknownCode)
            }
        }
    }

    /// A group worded before `requires.all-only-you` and
    /// `proposal.rule.none-approved` existed keeps its own words for them:
    /// `requires.all` and `proposal.rule`, never English in the middle of
    /// its language. A group that words neither gets CellBase's English.
    func testANarrowerCodeNotWordedSaysTheGroupsWiderOne() throws {
        let older = try GroupMessageTable(validating: [
            "requires.all": "alle eiere",
            "proposal.rule": "{rule}: krever {requires}. {approved} har godkjent.",
        ])
        XCTAssertEqual(older.sentence(.requiresAllOnlyYou), "alle eiere")
        XCTAssertEqual(
            older.sentence(.proposalRuleNoneApproved, ["rule": "Gi eller trekke rolle", "requires": "én eier", "approved": "0"]),
            "Gi eller trekke rolle: krever én eier. 0 har godkjent.")
        XCTAssertEqual(GroupMessageCode.requiresAllOnlyYou.unwordedFallsBackTo, .requiresAll)
        XCTAssertEqual(GroupMessageCode.proposalRuleNoneApproved.unwordedFallsBackTo, .proposalRule)
        XCTAssertEqual(
            GroupMessageCode.allCases.filter { $0.unwordedFallsBackTo != nil },
            [.requiresAllOnlyYou, .roleStatusRevokedOn, .proposalTitleOwnerAdd, .proposalTitleOwnerRemove,
             .proposalTitleAgreement, .proposalRuleNoneApproved, .journalGenesisOneOwner, .recipientResolvedAccepted,
             .recipientResolvedUnnamed, .recipientResolvedUnnamedAccepted])
        // A recipient without a name, in a group worded before that code
        // existed, is said in the group's words for an identity alone.
        let shortOnly = try GroupMessageTable(validating: ["identity.short": "identitet …{suffix}"])
        XCTAssertEqual(shortOnly.sentence(.recipientResolvedUnnamed, ["suffix": "zUHb"]), "identitet …zUHb")
        // A group worded before the titles per kind of policy change, the
        // revocation date and the invitation status existed says its own.
        let titled = try GroupMessageTable(validating: [
            "proposal.title.policy-amend-version": "Endre policy (v{version})",
            "role.status.revoked": "trukket",
            "recipient.resolved": "{label} (identitet …{suffix})",
            "journal.genesis": "Gruppa opprettet med policy v{version} (eiere: {names})",
        ])
        XCTAssertEqual(titled.sentence(.proposalTitleOwnerAdd, ["names": "Petter", "version": "2"]), "Endre policy (v2)")
        XCTAssertEqual(titled.sentence(.proposalTitleAgreement, ["template": "Alt", "version": "3"]), "Endre policy (v3)")
        XCTAssertEqual(titled.sentence(.roleStatusRevokedOn, ["date": "19.11"]), "trukket")
        XCTAssertEqual(titled.sentence(.recipientResolvedAccepted, ["label": "Ola", "suffix": "19ae"]), "Ola (identitet …19ae)")
        XCTAssertEqual(titled.sentence(.journalGenesisOneOwner, ["version": "1", "name": "Kjetil", "names": "Kjetil"]),
                       "Gruppa opprettet med policy v1 (eiere: Kjetil)")

        let neutral = GroupMessageTable.neutralEnglish
        XCTAssertEqual(neutral.sentence(.requiresAllOnlyYou), "all owners, which is only you now")
        XCTAssertEqual(
            neutral.sentence(.proposalRuleNoneApproved, ["rule": "Change policy or owners", "requires": "all owners"]),
            "Change policy or owners: needs all owners. Nobody has approved yet.")

        let worded = try GroupMessageTable(validating: [
            "requires.all": "alle eiere",
            "requires.all-only-you": "alle eiere, det er bare deg nå",
            "proposal.rule": "Krever {requires}. {approved} har godkjent.",
            "proposal.rule.none-approved": "Krever {requires}. Ingen har godkjent ennå.",
        ])
        XCTAssertEqual(
            worded.sentence(.proposalRuleNoneApproved, ["requires": worded.sentence(.requiresAllOnlyYou)]),
            "Krever alle eiere, det er bare deg nå. Ingen har godkjent ennå.")
    }

    func testAGroupWordsItsOwnSentences() throws {
        let table = try GroupMessageTable(validating: [
            "requires.all": "alle eiere",
            "owner.since": "eier siden {date}",
            "proposal.rule": "«{rule}» krever {requires}. {approved} har godkjent.",
            "format.date": "dd.MM.yyyy",
        ])
        XCTAssertEqual(table.sentence(.requiresAll), "alle eiere")
        XCTAssertEqual(table.sentence(.ownerSince, ["date": "01.12"]), "eier siden 01.12")
        XCTAssertEqual(
            table.sentence(.proposalRule, ["rule": "Gi eller trekke rolle", "requires": "alle eiere", "approved": "1"]),
            "«Gi eller trekke rolle» krever alle eiere. 1 har godkjent."
        )
        XCTAssertEqual(table.sentence(.dateFormat), "dd.MM.yyyy")
        // What it does not word is said in neutral English.
        XCTAssertEqual(table.sentence(.requiresOne), "one owner")
        XCTAssertEqual(table.sentences.count, 4)
        XCTAssertNotEqual(table, .neutralEnglish)

        // On the wire: one object, code to sentence, and decoding validates.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let small = try GroupMessageTable(validating: ["requires.all": "alle eiere", "requires.one": "én eier"])
        let encoded = try encoder.encode(small)
        XCTAssertEqual(String(decoding: encoded, as: UTF8.self), "{\"requires.all\":\"alle eiere\",\"requires.one\":\"én eier\"}")
        XCTAssertEqual(try JSONDecoder().decode(GroupMessageTable.self, from: encoded), small)
        XCTAssertEqual(try JSONDecoder().decode(GroupMessageTable.self, from: Data("{}".utf8)), .neutralEnglish)
        XCTAssertThrowsError(try JSONDecoder().decode(GroupMessageTable.self, from: Data("{\"requires.everyone\":\"x\"}".utf8)))
        XCTAssertThrowsError(try JSONDecoder().decode(GroupMessageTable.self, from: Data("{\"requires.all\":\"{count}\"}".utf8)))
    }

    func testTableRefusesWhatACellCouldNotSay() {
        func refusal(_ sentences: [String: String]) -> GroupMessageTableError? {
            do {
                _ = try GroupMessageTable(validating: sentences)
                return nil
            } catch {
                return error as? GroupMessageTableError
            }
        }
        // A code no cell says. The key itself is not carried in the error.
        XCTAssertEqual(refusal(["journal.deleted": "x"]), .unknownCode)
        XCTAssertEqual(refusal(["<script>": "x"]), .unknownCode)
        XCTAssertEqual(GroupMessageTableError.unknownCode.reasonCode, "unknown_message_code")

        // A software key is never passed over in silence (G12).
        XCTAssertEqual(refusal(["key.note.software": ""]), .emptySentence(.keyNoteSoftware))
        XCTAssertEqual(refusal(["key.note.software": " \n "]), .emptySentence(.keyNoteSoftware))
        XCTAssertEqual(refusal(["requires.one": ""]), .emptySentence(.requiresOne))

        XCTAssertEqual(
            refusal(["requires.one": String(repeating: "x", count: GroupMessageTable.maximumSentenceLength + 1)]),
            .sentenceTooLong(.requiresOne)
        )
        XCTAssertNil(refusal(["requires.one": String(repeating: "x", count: GroupMessageTable.maximumSentenceLength)]))
        for text in ["line\nbreak", "bell\u{0007}", "right-to-left\u{202E}", "zero\u{200B}width"] {
            XCTAssertEqual(refusal(["requires.one": text]), .unprintableCharacter(.requiresOne), text.debugDescription)
        }

        // Only the placeholders the code has, and no loose brace.
        XCTAssertEqual(refusal(["requires.count": "{number} owners"]), .unknownPlaceholder(.requiresCount))
        XCTAssertEqual(refusal(["requires.one": "{count} owner"]), .unknownPlaceholder(.requiresOne))
        XCTAssertEqual(refusal(["journal.created": "{actor}: {summary}"]), .unknownPlaceholder(.journalCreated))
        for text in ["{", "}", "{}", "{count", "count}", "{{count}}", "{count}{", "{ count }"] {
            XCTAssertEqual(refusal(["requires.count": text]), .unknownPlaceholder(.requiresCount), text)
        }
        XCTAssertNil(refusal(["requires.count": "{count}/{count}"]))

        // A sentence says what it is there to say: a group does not word
        // away who gets which role, which rule decides, or how many.
        XCTAssertEqual(refusal(["requires.count": "many"]), .missingPlaceholder(.requiresCount))
        XCTAssertEqual(refusal(["new-role.preview": "Confirm routine renewal."]), .missingPlaceholder(.newRolePreview))
        XCTAssertEqual(
            refusal(["new-role.preview": "{group} confirms {who} until {date}."]), .missingPlaceholder(.newRolePreview), "no role")
        XCTAssertEqual(
            refusal(["new-role.preview-cohort": "{group}: {who} is {role} until {date}."]),
            .missingPlaceholder(.newRolePreviewCohort), "no cohort")
        XCTAssertEqual(refusal(["new-role.rule": "You approve with a passkey."]), .missingPlaceholder(.newRoleRule))
        XCTAssertEqual(refusal(["proposal.rule": "Rule {rule} needs {requires}."]), .missingPlaceholder(.proposalRule))
        XCTAssertEqual(refusal(["proposal.rule": "{rule}: {approved} approved."]), .missingPlaceholder(.proposalRule))
        XCTAssertNil(refusal(["proposal.rule": "Needs {requires}. {approved} approved."]))
        XCTAssertEqual(
            refusal(["proposal.rule.none-approved": "{rule}: nobody has approved yet."]),
            .missingPlaceholder(.proposalRuleNoneApproved))
        XCTAssertEqual(
            refusal(["proposal.rule.none-approved": "Needs {requires}. {approved} approved."]),
            .unknownPlaceholder(.proposalRuleNoneApproved), "nobody is not a count")
        XCTAssertNil(refusal(["proposal.rule.none-approved": "Needs {requires}. Nobody has approved yet."]))
        XCTAssertEqual(refusal(["requires.all-only-you": "all {count}"]), .unknownPlaceholder(.requiresAllOnlyYou))
        XCTAssertEqual(refusal(["journal.approved": "Approved: {summary}"]), .missingPlaceholder(.journalApproved))
        XCTAssertEqual(refusal(["policy.label": "Policy since {date}"]), .missingPlaceholder(.policyLabel))
        // The group's own name is the one thing a preview may leave out.
        XCTAssertNil(refusal(["new-role.preview": "We confirm that {who} is {role} until {date}."]))
        XCTAssertNil(refusal(["new-role.preview-cohort": "We confirm that {who} is {role} in {cohort} until {date}."]))
        for code in GroupMessageCode.allCases {
            XCTAssertTrue(code.requiredPlaceholders.isSubset(of: code.placeholders), code.rawValue)
            let optional = code.placeholders.subtracting(code.requiredPlaceholders)
            // The name of the action class may be left off a proposal's rule
            // line: the proposal's title stands over it (approved v2 image).
            let ruleLine: Set<GroupMessageCode> = [.proposalRule, .proposalRuleNoneApproved]
            XCTAssertTrue(
                optional.isEmpty || optional == ["group"] || (ruleLine.contains(code) && optional == ["rule"]),
                code.rawValue)
        }
        XCTAssertEqual(GroupMessageTableError.missingPlaceholder(.requiresCount).reasonCode, "missing_placeholder")

        // A software key is not passed over with a full stop either (G12).
        for text in [".", "-", "ok", "1234567890 !!!", "Test."] {
            XCTAssertEqual(refusal(["key.note.software": text]), .sentenceTooShort(.keyNoteSoftware), text)
        }
        XCTAssertNil(refusal(["key.note.software": "Test key only."]))
        XCTAssertNil(refusal(["requires.all": "all"]), "only the key note has a least length")
        XCTAssertEqual(GroupMessageTableError.sentenceTooShort(.keyNoteSoftware).reasonCode, "sentence_too_short")

        // Length is in code points: marks stacked on one letter count.
        let stacked = "x" + String(repeating: "\u{0301}", count: GroupMessageTable.maximumSentenceLength)
        XCTAssertEqual(stacked.count, 1)
        XCTAssertEqual(refusal(["requires.one": stacked]), .sentenceTooLong(.requiresOne))
        XCTAssertNil(refusal(["requires.one": String(stacked.unicodeScalars.dropLast().map(Character.init))]))

        // A script that is written with joiners can word its sentences; what
        // shows nothing, or is newer than every runtime knows, cannot be in one.
        XCTAssertNil(refusal(["owner.roles.heading": "\u{0645}\u{06CC}\u{200C}\u{062F}\u{0647}\u{062F}"]))
        for text in ["\u{200C}first", "after \u{200D}space", "blank\u{3164}", "braille\u{2800}", "soft\u{00AD}hyphen", "new \u{1FADC}"] {
            XCTAssertEqual(refusal(["requires.one": text]), .unprintableCharacter(.requiresOne), text.debugDescription)
        }

        // Separators are mostly white space, and short.
        XCTAssertNil(refusal(["separator.details": " | ", "separator.names": " "]))
        XCTAssertNil(refusal(["separator.names": "\u{3001}"]))
        XCTAssertEqual(refusal(["separator.names": ""]), .emptySentence(.nameSeparator))
        XCTAssertEqual(refusal(["separator.details": " \n "]), .unprintableCharacter(.detailSeparator))
        XCTAssertEqual(refusal(["separator.details": "{count}"]), .unknownPlaceholder(.detailSeparator))
        XCTAssertEqual(
            refusal(["separator.details": String(repeating: "-", count: GroupMessageTable.maximumSeparatorLength + 1)]),
            .sentenceTooLong(.detailSeparator))
        XCTAssertEqual(refusal(["separator.details": "a\u{200C}b"]), .unprintableCharacter(.detailSeparator))

        // A date pattern is a date pattern.
        XCTAssertNil(refusal(["format.date": "dd.MM.yyyy", "format.day-month": "d/M"]))
        for text in ["{date}", "HH:mm", "dd.MM 'at' HH", "yyyy", "long", "dd.MM HH:mm", "d\u{0301}M"] {
            XCTAssertEqual(refusal(["format.date": text]), .invalidDatePattern(.dateFormat), text)
        }
        // The journal's pattern has a time in it, and only that one has.
        XCTAssertNil(refusal(["format.day-month-time": "dd.MM HH:mm"]))
        XCTAssertNil(refusal(["format.day-month-time": "d/M H:mm"]))
        for text in ["dd.MM", "HH:mm", "dd.MM HH", "dd.MM HH:mm:ss", "dd.MM 'kl' HH:mm", "{date}"] {
            XCTAssertEqual(refusal(["format.day-month-time": text]), .invalidDatePattern(.dayMonthTimeFormat), text)
        }
        XCTAssertEqual(refusal(["format.day-month": "dd.MM HH:mm"]), .invalidDatePattern(.dayMonthFormat))
    }

    func testValuesAreNotReadAsPatterns() throws {
        let table = GroupMessageTable.neutralEnglish
        // A summary that looks like a placeholder is shown as it is, once.
        XCTAssertEqual(
            table.sentence(.journalApproved, ["actor": "{summary}", "summary": "{actor} {actor}"]),
            "Approved by {summary}: {actor} {actor}"
        )
        // A name with no value leaves nothing behind.
        XCTAssertEqual(table.sentence(.journalApproved, ["summary": "x"]), "Approved by : x")
        XCTAssertEqual(table.sentence(.ownerSince), "owner since ")
        // A value for a name the sentence does not have is not used.
        XCTAssertEqual(table.sentence(.requiresOne, ["count": "9"]), "one owner")
    }

    // MARK: Role catalogue

    func testRoleCatalogueWire() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let closed = GroupRoleCatalogue.closed([
            GroupRole(id: TestRole.student, labels: ["nb-NO": "Student", "en-US": "Student"]),
            GroupRole(id: TestRole.researcher, labels: ["nb-NO": "Forsker", "en-US": "Researcher"]),
        ])
        XCTAssertEqual(
            String(decoding: try encoder.encode(closed), as: UTF8.self),
            "{\"mode\":\"closed\",\"roles\":[{\"id\":\"\(TestRole.student)\",\"labels\":{\"en-US\":\"Student\",\"nb-NO\":\"Student\"}},{\"id\":\"\(TestRole.researcher)\",\"labels\":{\"en-US\":\"Researcher\",\"nb-NO\":\"Forsker\"}}]}"
        )
        XCTAssertEqual(String(decoding: try encoder.encode(GroupRoleCatalogue.open), as: UTF8.self), "{\"mode\":\"open\"}")
        XCTAssertEqual(try JSONDecoder().decode(GroupRoleCatalogue.self, from: try encoder.encode(closed)), closed)
        XCTAssertEqual(try JSONDecoder().decode(GroupRoleCatalogue.self, from: Data("{\"mode\":\"open\"}".utf8)), .open)
        XCTAssertEqual(
            try JSONDecoder().decode(GroupRoleCatalogue.self, from: Data("{\"mode\":\"closed\",\"roles\":[]}".utf8)),
            .closed([])
        )
        for raw in [
            "{}",
            "{\"mode\":\"closed\"}",
            "{\"mode\":\"open\",\"roles\":[]}",
            "{\"mode\":\"anything\"}",
            "{\"roles\":[]}",
            "{\"mode\":\"closed\",\"roles\":[{\"id\":\"\(TestRole.student)\",\"labels\":{\"en\":\"A\"}},{\"id\":\"\(TestRole.student)\",\"labels\":{\"en\":\"B\"}}]}",
            // A role id that is a word, not a `GroupIdentifier`.
            "{\"mode\":\"closed\",\"roles\":[{\"id\":\"student\",\"labels\":{\"en\":\"Student\"}}]}",
            // One label for the whole role, as before iteration 6.
            "{\"mode\":\"closed\",\"roles\":[{\"id\":\"\(TestRole.student)\",\"label\":\"Student\"}]}",
            // Two roles with one label in one language.
            "{\"mode\":\"closed\",\"roles\":[{\"id\":\"\(TestRole.student)\",\"labels\":{\"en\":\"A\"}},{\"id\":\"\(TestRole.researcher)\",\"labels\":{\"en\":\"A\"}}]}",
            "{\"mode\":\"closed\",\"roles\":[{\"id\":\"a\"}]}",
            "\"open\"",
        ] {
            XCTAssertThrowsError(try JSONDecoder().decode(GroupRoleCatalogue.self, from: Data(raw.utf8)), raw)
        }
    }

    func testRoleCatalogueValidates() {
        let closed = GroupRoleCatalogue.closed([GroupRole(id: TestRole.student, labels: ["nb-NO": "Student", "en-US": "Student"])])
        XCTAssertNoThrow(try closed.validate())
        XCTAssertNoThrow(try GroupRoleCatalogue.open.validate())
        XCTAssertNoThrow(try GroupRoleCatalogue.closed([]).validate())
        XCTAssertTrue(closed.allows(TestRole.student))
        XCTAssertFalse(closed.allows("Student"), "ids are compared as they are")
        XCTAssertFalse(closed.allows(TestRole.moderator.rawValue))
        XCTAssertFalse(GroupRoleCatalogue.closed([]).allows(TestRole.student))
        XCTAssertTrue(GroupRoleCatalogue.open.allows(TestRole.moderator.rawValue))
        XCTAssertFalse(GroupRoleCatalogue.open.allows(""))
        XCTAssertFalse(GroupRoleCatalogue.open.allows(" " + TestRole.moderator.rawValue))
        XCTAssertFalse(GroupRoleCatalogue.open.allows(TestRole.moderator.rawValue + " "), "nothing is trimmed")
        XCTAssertFalse(GroupRoleCatalogue.open.allows("m8c3v6\nn2p5wb"))
        XCTAssertFalse(GroupRoleCatalogue.open.allows("moderator"), "a word is not a role id")
        XCTAssertFalse(GroupRoleCatalogue.open.allows("M8C3V6N2P5WB"), "upper case is not in the alphabet")

        let bad: [[GroupRole]] = [
            [GroupRole(id: TestRole.student, labels: ["en-US": "A"]), GroupRole(id: TestRole.student, labels: ["en-US": "Again"])],
            [GroupRole(id: "", labels: ["en-US": "A"])],
            [GroupRole(id: TestRole.student + " ", labels: ["en-US": "A"])],
            [GroupRole(id: "a", labels: ["en-US": "A"])],
            [GroupRole(id: String(repeating: "a", count: GroupIdentifier.length + 1), labels: ["en-US": "A"])],
            [GroupRole(id: TestRole.student, labels: ["en-US": ""])],
            [GroupRole(id: TestRole.student, labels: ["en-US": String(repeating: "A", count: 121)])],
            [GroupRole(id: TestRole.student, labels: ["en-US": "A\u{202E}"])],
            (0...GroupRoleCatalogue.maximumRoles).map { GroupRole(id: String(format: "role-%07d", $0), labels: ["en-US": "Role \($0)"]) },
            // No label at all, a label under something that is not a
            // language tag, and a label with space around it.
            [GroupRole(id: TestRole.student, labels: [:])],
            [GroupRole(id: TestRole.student, labels: ["english": "A"])],
            [GroupRole(id: TestRole.student, labels: ["nb_NO": "A"])],
            [GroupRole(id: TestRole.student, labels: [" en": "A"])],
            [GroupRole(id: TestRole.student, labels: ["en-US": " A"])],
            [GroupRole(id: TestRole.student, labels: Dictionary(uniqueKeysWithValues: (0...GroupRoleCatalogue.maximumLabelsPerRole).map {
                (String(format: "x-%03d", $0).replacingOccurrences(of: "x-", with: "xx-"), "A\($0)")
            }))],
        ]
        for roles in bad {
            XCTAssertThrowsError(try GroupRoleCatalogue.closed(roles).validate()) { error in
                XCTAssertEqual(error as? GroupDefinitionError, .invalidRoleCatalogue)
            }
        }
        XCTAssertEqual(KeyCustodyRequirement(rawValue: "nonExportableRequired"), .nonExportableRequired)
        XCTAssertEqual(KeyCustodyRequirement(rawValue: "softwareTestKeyAllowed"), .softwareTestKeyAllowed)
        XCTAssertNil(KeyCustodyRequirement(rawValue: "true"))
    }
}
