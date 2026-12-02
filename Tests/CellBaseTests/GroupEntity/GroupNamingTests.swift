// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
@testable import CellBase

// The values that name a group (design §3.3, §4, §7).
//   anchor is validated, also when decoded   testAnchorIsEntityColonSlug, testAnchorDecodingValidates
//   two identity contexts per group          testAnchorGivesTheTwoIdentityContexts
//   cell names                               testNamesAreDerivedOrValidated, testNamesDecodingValidates
//   name folding (display_name_taken)        testDisplayNameFolding
//   what a text may hold, and its length     testTextRules
//   the same verdict on every runtime        testTextRulesAreTheSameOnEveryRuntime
final class GroupNamingTests: XCTestCase {

    func testAnchorIsEntityColonSlug() throws {
        for id in ["entity:abc", "entity:a-b", "entity:ifi-informasjonssystemer", "entity:g-my-group",
                   "entity:123", "entity:" + String(repeating: "a", count: 48)] {
            XCTAssertEqual(try GroupAnchor(validating: id).id, id)
        }
        for id in ["", "entity:", "entity:ab", "abc", "group:abc", "ENTITY:abc", "entity:Abc", "entity:a_b",
                   "entity:a b", "entity:a.b", "entity:-ab", "entity:ab-", "entity:abc\n", " entity:abc",
                   "entity:abc:custodian", "entity:entity:abc", "entity:åbc", "entity:a/b", "entity:../x",
                   "entity:" + String(repeating: "a", count: 49)] {
            XCTAssertThrowsError(try GroupAnchor(validating: id), id) { error in
                XCTAssertEqual(error as? GroupNameError, .invalidAnchor)
            }
        }
        XCTAssertEqual(GroupNameError.invalidAnchor.reasonCode, "invalid_anchor")
        XCTAssertEqual(try GroupAnchor(slug: "my-group").id, "entity:my-group")
        XCTAssertEqual(try GroupAnchor(validating: "entity:my-group").slug, "my-group")
        XCTAssertThrowsError(try GroupAnchor(slug: "entity:my-group"))

        // The range reserved for groups created at runtime.
        XCTAssertTrue(try GroupAnchor(validating: "entity:g-my-group").isRuntimeCreated)
        XCTAssertFalse(try GroupAnchor(validating: "entity:my-group").isRuntimeCreated)
        XCTAssertFalse(try GroupAnchor(validating: "entity:group").isRuntimeCreated)
        XCTAssertEqual(GroupAnchor.runtimeSlugPrefix, "g-")
    }

    func testAnchorGivesTheTwoIdentityContexts() throws {
        let anchor = try GroupAnchor(validating: "entity:my-group")
        XCTAssertEqual(anchor.ownerContext, "entity:my-group")
        XCTAssertEqual(anchor.custodianContext, "entity:my-group:custodian")
        XCTAssertNotEqual(anchor.ownerContext, anchor.custodianContext)
        // No anchor is another anchor's custodian context: ":" is not in a slug.
        XCTAssertThrowsError(try GroupAnchor(validating: anchor.custodianContext))
        XCTAssertEqual(Set([anchor, try GroupAnchor(validating: "entity:my-group")]).count, 1)
    }

    func testAnchorDecodingValidates() throws {
        let anchor = try GroupAnchor(validating: "entity:my-group")
        let encoded = try JSONEncoder().encode([anchor])
        XCTAssertEqual(String(decoding: encoded, as: UTF8.self), "[\"entity:my-group\"]")
        XCTAssertEqual(try JSONDecoder().decode([GroupAnchor].self, from: encoded), [anchor])
        for raw in ["[\"entity:My-Group\"]", "[\"my-group\"]", "[\"entity:my-group:custodian\"]", "[{\"id\":\"entity:my-group\"}]", "[7]"] {
            XCTAssertThrowsError(try JSONDecoder().decode([GroupAnchor].self, from: Data(raw.utf8)), raw)
        }
    }

    func testNamesAreDerivedOrValidated() throws {
        let anchor = try GroupAnchor(validating: "entity:my-group")
        let derived = GroupNames(derivedFrom: anchor)
        XCTAssertEqual(derived.group, "Group-my-group")
        XCTAssertEqual(derived.vault, "GroupVault-my-group")
        XCTAssertEqual(derived.groupEndpoint, "cell:///Group-my-group")
        XCTAssertEqual(derived.vaultEndpoint, "cell:///GroupVault-my-group")
        // What is derived passes the same check as what is typed, for the
        // longest slug too.
        let longest = GroupNames(derivedFrom: try GroupAnchor(slug: String(repeating: "a", count: 48)))
        XCTAssertEqual(try GroupNames(validatingGroup: longest.group, vault: longest.vault), longest)
        XCTAssertEqual(try GroupNames(validatingGroup: derived.group, vault: derived.vault), derived)

        let chosen = try GroupNames(validatingGroup: "My_Group1", vault: "My-Vault")
        XCTAssertEqual(chosen.group, "My_Group1")
        XCTAssertEqual(chosen.foldedNames, ["my_group1", "my-vault"])

        for bad in ["", "ab", "1Group", "-Group", "Group Name", "Group/Name", "Group.Name", "../Group", "Gruppé",
                    "Group\u{0000}", "cell:///Group", String(repeating: "g", count: 65)] {
            XCTAssertThrowsError(try GroupNames(validatingGroup: bad, vault: "GoodVault"), bad) { error in
                XCTAssertEqual(error as? GroupNameError, .invalidCellName)
            }
            XCTAssertThrowsError(try GroupNames(validatingGroup: "GoodGroup", vault: bad), bad) { error in
                XCTAssertEqual(error as? GroupNameError, .invalidCellName)
            }
        }
        // One cell cannot be both, also on storage that ignores case.
        for (group, vault) in [("Same", "Same"), ("Same", "same"), ("SAME", "same")] {
            XCTAssertThrowsError(try GroupNames(validatingGroup: group, vault: vault)) { error in
                XCTAssertEqual(error as? GroupNameError, .cellNamesCollide)
            }
        }
        // The node's directory cell keeps its name.
        for name in ["Groups", "groups", "GROUPS"] {
            XCTAssertThrowsError(try GroupNames(validatingGroup: name, vault: "GoodVault")) { error in
                XCTAssertEqual(error as? GroupNameError, .reservedCellName)
            }
            XCTAssertThrowsError(try GroupNames(validatingGroup: "GoodGroup", vault: name)) { error in
                XCTAssertEqual(error as? GroupNameError, .reservedCellName)
            }
        }
        XCTAssertEqual(GroupNames.directoryCellName, "Groups")
    }

    func testNamesDecodingValidates() throws {
        let names = try GroupNames(validatingGroup: "TheGroup", vault: "TheVault")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let encoded = try encoder.encode(names)
        XCTAssertEqual(String(decoding: encoded, as: UTF8.self), "{\"group\":\"TheGroup\",\"vault\":\"TheVault\"}")
        XCTAssertEqual(try JSONDecoder().decode(GroupNames.self, from: encoded), names)
        for raw in [
            "{\"group\":\"TheGroup\",\"vault\":\"thegroup\"}",
            "{\"group\":\"The/Group\",\"vault\":\"TheVault\"}",
            "{\"group\":\"Groups\",\"vault\":\"TheVault\"}",
            "{\"group\":\"TheGroup\"}",
            "{\"vault\":\"TheVault\"}",
        ] {
            XCTAssertThrowsError(try JSONDecoder().decode(GroupNames.self, from: Data(raw.utf8)), raw)
        }
    }

    /// Design §7: a name that equals an existing group's after NFKC, case and
    /// white space folding is taken.
    func testDisplayNameFolding() {
        let cases: [(String, String)] = [
            ("Informasjonssystemer (Ifi, UiO)", "informasjonssystemer (ifi, uio)"),
            ("  Informasjonssystemer   (Ifi,\tUiO) \n", "informasjonssystemer (ifi, uio)"),
            ("ＩｎｆｏｒｍａｓｊｏｎｓＳＹＳＴＥＭＥＲ", "informasjonssystemer"),         // full width
            ("A\u{00A0}B\u{3000}C\u{2003}D", "a b c d"),                              // other spaces
            ("ﬁre", "fire"),                                                          // ligature
            ("Å", "å"),
            ("A\u{030A}", "å"),                                                       // combining ring
            ("ÆØÅ Gruppe", "æøå gruppe"),
            ("ΟΔΟΣ", "οδοσ"),                                                         // final sigma
            ("οδος", "οδοσ"),
            ("①②", "12"),
            ("\u{2121} \u{3392}", "tel mhz"),                                         // compatibility forms that hold capitals
            ("Straße", "strasse"),                                                    // case folding, not lower case
            ("STRASSE", "strasse"),
            ("\u{1E9E}", "ss"),                                                       // capital sharp s
            ("Sty\u{200C}ret", "styret"),                                             // joiners do not show
            ("Sty\u{200D}ret", "styret"),
            ("\u{2764}\u{FE0F}", "\u{2764}"),
            ("\u{0645}\u{06CC}\u{200C}\u{062F}\u{0647}\u{062F}", "\u{0645}\u{06CC}\u{062F}\u{0647}\u{062F}"),
            ("", ""),
            (" \t\n", ""),
        ]
        for (input, expected) in cases {
            XCTAssertEqual(GroupNameFolding.fold(input), expected, "fold(\(input.debugDescription))")
            XCTAssertEqual(GroupNameFolding.fold(GroupNameFolding.fold(input)), expected, "folding twice changes nothing")
        }
        // Stated limit: letters from another script that look the same are
        // not folded together.
        XCTAssertNotEqual(GroupNameFolding.fold("Gruppe"), GroupNameFolding.fold("Grupp\u{0435}"))
    }

    func testTextRules() {
        XCTAssertEqual(GroupNameRules.length("A\u{0301}\u{0301}"), 3)
        XCTAssertEqual(GroupNameRules.length("\u{1F600}"), 1)
        XCTAssertEqual(GroupNameRules.length(""), 0)

        for value: UInt32 in [0x00, 0x07, 0x0A, 0x7F, 0x85, 0xAD, 0x34F, 0x61C, 0x115F, 0x1160, 0x17B4, 0x180B, 0x200B,
                              0x200E, 0x202E, 0x2028, 0x2029, 0x2060, 0x2066, 0x2800, 0x3164, 0xFE00, 0xFEFF, 0xFFA0,
                              0xFFF9, 0xE000, 0x378, 0x1BCA0, 0x1D173, 0xE0001, 0xE0100, 0xF0000, 0x10FFFF,
                              0x1FADC, 0x1C89, 0x1CC00, 0x200C, 0x200D, 0xFE0F] {
            XCTAssertTrue(GroupNameRules.isUnprintable(Unicode.Scalar(value)!), String(value, radix: 16))
        }
        for value: UInt32 in [0x20, 0x41, 0xA0, 0xE5, 0x301, 0x3000, 0x4E2D, 0x1F600, 0x1FAE8, 0x2764, 0x645] {
            XCTAssertFalse(GroupNameRules.isUnprintable(Unicode.Scalar(value)!), String(value, radix: 16))
        }
        XCTAssertTrue(GroupNameRules.hasUnprintable("a\u{200C}b"))
        XCTAssertFalse(GroupNameRules.hasUnprintableInDisplayText("a\u{200C}b"))
        XCTAssertFalse(GroupNameRules.hasUnprintableInDisplayText("a\u{FE0F}\u{200D}b\u{FE0F}"))
        XCTAssertTrue(GroupNameRules.hasUnprintableInDisplayText("\u{200C}b"))
        XCTAssertTrue(GroupNameRules.hasUnprintableInDisplayText("a \u{200C}b"))
        XCTAssertTrue(GroupNameRules.hasUnprintableInDisplayText("a\u{200D}\u{200D}b"))
        XCTAssertTrue(GroupNameRules.hasUnprintableInDisplayText("a\u{200B}b"))
        XCTAssertTrue(GroupNameRules.hasUnprintableInDisplayText("a\u{202E}b"))
        // Every joiner is in the list of what shows nothing; the display
        // rule is the only place one is let through.
        for joiner in GroupNameRules.joiners {
            XCTAssertTrue(GroupNameRules.invisibleRanges.contains { $0.contains(joiner) })
        }
        XCTAssertTrue(GroupNameRules.maximumUnicodeAge == (15, 0))
    }

    /// One digest over every Unicode scalar: which of them a group's text
    /// may hold, and what each folds to. The runtime's own Unicode tables go
    /// into both, so a runtime whose tables say something else fails here,
    /// and not in a group that starts on one node and is refused on another.
    ///
    /// One line per scalar that text may hold, in code point order:
    /// the scalar in lower-case hex, `;`, the scalars of its fold in hex with
    /// one space between, and a line feed. The digest is the SHA-256 of all
    /// the lines. `fixtures/interop/v1/group.contract.json` carries it.
    func testTextRulesAreTheSameOnEveryRuntime() {
        XCTAssertEqual(GroupTextRulesDigest.computed, GroupTextRulesDigest.expectedSHA256Hex)
    }
}
