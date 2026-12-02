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
}
