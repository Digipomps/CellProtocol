// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
@testable import CellBase

// The owner surface built from a group's definition (design §3.2, §9, step 23).
//   Informasjonssystemer gets the approved files, byte for byte, from its
//   definition alone                       testFixtureGroupGetsTheApprovedSkeletonsByteForByte
//   the configuration carries them, bound to the group cell only
//                                          testFixtureGroupConfigurationCarriesTheApprovedSkeleton
//   another group's surface references only its own cells
//                                          testAnotherGroupsSurfaceReferencesOnlyItsOwnCells
//   the words are those of the definition that names the cell
//                                          testSurfaceWordsAreThoseOfTheGroupThatSigns
//   two groups in one process, one skeleton
//                                          testTwoGroupsShareTheSkeletonAndNothingElse
//   every text is data, shown once         testEveryTextCodeIsShownOnceOnItsSurface
//   a text is validated                    testSurfaceTextRefusesWhatASurfaceCouldNotShow
//   a text is never a pattern or JSON      testTextIsEscapedAndNeverReadAsAMarker
//   the display name is held to its rules  testDisplayNameIsHeldToTheDefinitionRules
//   a date typed as the hint shows is taken
//                                          testDateHintIsADateTheGroupTakes
final class GroupSurfaceConfigurationTests: GroupEntityPureTestCase {
    private let approvedFiles: [GroupSurface: String] = [
        .owner: "gruppe.v2.json", .newRole: "gi-rolle.v2.json", .myRoles: "min-rolle.v2.json",
    ]

    /// The endpoint `surface` of the group `names` names reads.
    private func endpoint(_ surface: GroupSurface, _ names: GroupNames) -> String {
        surface == .myRoles ? names.membershipEndpoint : names.groupEndpoint
    }

    private func fixtureDefinition() throws -> GroupDefinition {
        try GroupDefinition.decode(try Data(contentsOf: FixtureGroup.fixtureURL("group-definition.informasjonssystemer.json")))
    }

    private func approved(_ surface: GroupSurface) throws -> Data {
        try Data(contentsOf: FixtureGroup.fixtureURL(try XCTUnwrap(approvedFiles[surface])))
    }

    /// JSON with sorted keys: equal for equal documents.
    private func canonical(_ object: Any) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .fragmentsAllowed]), as: UTF8.self)
    }

    private func json(_ data: Data) throws -> String {
        try canonical(try JSONSerialization.jsonObject(with: data))
    }

    /// Every string the skeleton holds under `key`, in order.
    private func strings(_ key: String, in node: Any) -> [String] {
        if let list = node as? [Any] {
            return list.flatMap { strings(key, in: $0) }
        }
        guard let object = node as? [String: Any] else { return [] }
        var found: [String] = []
        for name in object.keys.sorted() {
            if name == key, let text = object[name] as? String {
                found.append(text)
            } else if let value = object[name] {
                found += strings(key, in: value)
            }
        }
        return found
    }

    /// The skeleton as the type encodes it, without what the type adds: a
    /// `Picker` is encoded with an `id` it makes anew and with an empty
    /// `elements`. Nothing else is taken out, and only from a Picker.
    private func withoutPickerDefaults(_ node: Any) -> Any {
        if let list = node as? [Any] {
            return list.map(withoutPickerDefaults)
        }
        guard var object = node as? [String: Any] else { return node }
        for (key, value) in object {
            if key == "Picker", var picker = value as? [String: Any] {
                if let id = picker["id"] as? String, UUID(uuidString: id) != nil {
                    picker.removeValue(forKey: "id")
                }
                if let elements = picker["elements"] as? [Any], elements.isEmpty {
                    picker.removeValue(forKey: "elements")
                }
                object[key] = withoutPickerDefaults(picker)
            } else {
                object[key] = withoutPickerDefaults(value)
            }
        }
        return object
    }

    /// The skeleton a configuration carries, as the type encodes it, less
    /// what the type adds to a Picker.
    private func carried(_ configuration: CellConfiguration) throws -> String {
        let data = try JSONEncoder().encode(try XCTUnwrap(configuration.skeleton))
        return try canonical(withoutPickerDefaults(try JSONSerialization.jsonObject(with: data)))
    }

    /// The skeleton with every text a person reads taken out.
    private func withoutTexts(_ node: Any) -> Any {
        if let list = node as? [Any] {
            return list.map(withoutTexts)
        }
        guard var object = node as? [String: Any] else { return node }
        for (key, value) in object {
            if ["text", "label", "placeholder"].contains(key), value is String {
                object[key] = "·"
            } else {
                object[key] = withoutTexts(value)
            }
        }
        return object
    }

    /// The keypaths a skeleton reads or calls, root-scoped ones only: an
    /// item's own keypath in a list row names no cell.
    private func rootKeypaths(in node: Any) -> Set<String> {
        var paths = Set<String>()
        for key in ["keypath", "sourceKeypath", "targetKeypath", "selectionStateKeypath"] {
            paths.formUnion(strings(key, in: node).filter { $0.contains(".") })
        }
        return paths
    }

    // MARK: The fixture group

    func testFixtureGroupGetsTheApprovedSkeletonsByteForByte() throws {
        // Nothing but the definition: the words are its own `messages`.
        let definition = try fixtureDefinition()
        XCTAssertEqual(definition.names, FixtureGroup.names)
        for surface in GroupSurface.allCases {
            let built = try GroupSurfaceConfiguration.skeletonData(surface, for: definition)
            let expected = try approved(surface)
            XCTAssertEqual(
                built, expected,
                "\(surface): the built skeleton is not \(approvedFiles[surface]!). Built:\n\(String(decoding: built, as: UTF8.self))"
            )
        }
    }

    func testFixtureGroupConfigurationCarriesTheApprovedSkeleton() throws {
        let definition = try fixtureDefinition()
        for surface in GroupSurface.allCases {
            let configuration = try GroupSurfaceConfiguration.make(surface, for: definition)
            XCTAssertEqual(configuration.cellReferences?.map(\.endpoint), [endpoint(surface, definition.names)])
            XCTAssertEqual(configuration.cellReferences?.map(\.label), [surface.referenceLabel])
            // The membership cell has no flow: «Mine roller» does not subscribe.
            XCTAssertEqual(configuration.cellReferences?.map(\.subscribeFeed), [surface != .myRoles])
            XCTAssertNil(configuration.discovery, "a group surface is not one anybody finds")

            // The skeleton the configuration carries says what the approved
            // file says, also after a round trip through the type. The type
            // gives each Picker an id and an empty element list; that is all
            // it adds, and it drops nothing.
            XCTAssertEqual(try carried(configuration), try json(try approved(surface)), "\(surface)")
            let again = try JSONDecoder().decode(CellConfiguration.self, from: try JSONEncoder().encode(configuration))
            XCTAssertEqual(try carried(again), try json(try approved(surface)))
            XCTAssertEqual(again.cellReferences?.map(\.endpoint), [endpoint(surface, definition.names)])
            let alone = try JSONEncoder().encode(GroupSurfaceConfiguration.skeleton(surface, for: definition))
            XCTAssertEqual(
                try canonical(withoutPickerDefaults(try JSONSerialization.jsonObject(with: alone))),
                try json(try approved(surface))
            )
        }
        XCTAssertEqual(try GroupSurfaceConfiguration.make(.owner, for: definition).name, FixtureGroup.displayName)
        XCTAssertEqual(try GroupSurfaceConfiguration.make(.newRole, for: definition).name, "Gi rolle i Informasjonssystemer")
        XCTAssertEqual(try GroupSurfaceConfiguration.make(.myRoles, for: definition).name, "Mine roller")
        XCTAssertEqual(
            try GroupSurfaceConfiguration.make(.myRoles, for: definition).cellReferences?.first?.endpoint,
            GroupSurfaceConfiguration.myRoleReference(for: definition).endpoint)
    }

    // MARK: Many groups

    func testAnotherGroupsSurfaceReferencesOnlyItsOwnCells() async throws {
        let other = try await makeOtherDefinition()
        XCTAssertEqual(other.names, GroupNames(derivedFrom: other.anchor))
        let fixture = try fixtureDefinition()
        let forbidden = [
            fixture.names.group, fixture.names.vault, fixture.displayName, "Informasjonssystemer",
            other.names.vault, other.anchor.id,
        ]
        for surface in GroupSurface.allCases {
            let configuration = try GroupSurfaceConfiguration.make(surface, for: other)
            XCTAssertEqual(configuration.cellReferences?.count, 1)
            XCTAssertEqual(configuration.cellReferences?.first?.endpoint, endpoint(surface, other.names))
            XCTAssertEqual(configuration.cellReferences?.first?.label, surface.referenceLabel)
            XCTAssertEqual(configuration.cellReferences?.first?.subscriptions.isEmpty, true)
            XCTAssertEqual(configuration.cellReferences?.first?.setKeysAndValues.isEmpty, true)

            // Nothing in the configuration names the fixture group, the
            // group's own vault or its anchor.
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            let encoded = String(decoding: try encoder.encode(configuration), as: UTF8.self)
            for name in forbidden {
                XCTAssertFalse(encoded.contains(name), "\(surface): the configuration names \(name)")
            }
            XCTAssertEqual(encoded.components(separatedBy: "cell:///").count - 1, 1, "\(surface): one cell reference, no other endpoint")

            // Every keypath the skeleton reads or calls goes through the
            // label, and the label is bound to the group's own cell (its
            // membership cell for «Mine roller»).
            let skeleton = withoutPickerDefaults(
                try JSONSerialization.jsonObject(with: try JSONEncoder().encode(XCTUnwrap(configuration.skeleton)))
            )
            let paths = rootKeypaths(in: skeleton)
            XCTAssertFalse(paths.isEmpty)
            for path in paths {
                XCTAssertTrue(path.hasPrefix(surface.referenceLabel + "."), "\(surface): \(path) is not read through its label")
            }

            // And it is the approved skeleton, with other words.
            XCTAssertEqual(
                try canonical(withoutTexts(skeleton)),
                try canonical(withoutTexts(try JSONSerialization.jsonObject(with: try approved(surface)))),
                "\(surface): another group gets another skeleton"
            )
            XCTAssertEqual(configuration.name, GroupSurfaceConfiguration.text(
                surface.titleCode, displayName: other.displayName, messages: .neutralEnglish
            ))
        }
    }

    func testSurfaceWordsAreThoseOfTheGroupThatSigns() async throws {
        // The fixture group words its surface in Norwegian, and its new-role
        // title names it as written. Another group gets none of those words:
        // the words come from the definition that names the cell, and a
        // surface cannot be built from one group's words and another's cell.
        let fixture = try fixtureDefinition()
        let fixtureWords = Set(GroupSurface.allCases.flatMap(\.codes).compactMap { code -> String? in
            let said = fixture.messages.sentence(code, ["group": fixture.displayName])
            return said == code.neutralEnglish ? nil : said
        })
        XCTAssertTrue(fixtureWords.contains("Gi rolle i Informasjonssystemer"))
        XCTAssertTrue(fixtureWords.contains("Godkjenn og gi rolle"))
        let other = try await makeOtherDefinition()
        for surface in GroupSurface.allCases {
            let shown = Set(["text", "label", "placeholder"].flatMap { key in
                strings(key, in: (try? JSONSerialization.jsonObject(
                    with: GroupSurfaceConfiguration.skeletonData(surface, for: other))) as Any)
            })
            XCTAssertFalse(shown.isEmpty)
            XCTAssertTrue(shown.isDisjoint(with: fixtureWords), "\(surface): \(shown.intersection(fixtureWords))")
        }

        // A group that words its own surface sees its words, its name and its
        // cell, and nothing else.
        let worded = try await makeOtherDefinition(
            slug: "worded-group",
            displayName: "Worded group",
            messages: try GroupMessageTable(validating: [
                "new-role.title": "Rolle i {group}",
                "new-role.submit": "Gi rollen",
                "owner.about": "Om gruppa.",
            ])
        )
        let newRole = try GroupSurfaceConfiguration.make(.newRole, for: worded)
        XCTAssertEqual(newRole.name, "Rolle i Worded group")
        XCTAssertEqual(newRole.cellReferences?.map(\.endpoint), [worded.names.groupEndpoint])
        let newRoleObject = try JSONSerialization.jsonObject(with: try GroupSurfaceConfiguration.skeletonData(.newRole, for: worded))
        XCTAssertEqual(strings("text", in: newRoleObject).first, "Rolle i Worded group")
        XCTAssertTrue(strings("label", in: newRoleObject).contains("Gi rollen"))
        XCTAssertFalse(strings("label", in: newRoleObject).contains(GroupMessageCode.newRoleSubmit.neutralEnglish))
        let ownerObject = try JSONSerialization.jsonObject(with: try GroupSurfaceConfiguration.skeletonData(.owner, for: worded))
        XCTAssertEqual(Array(strings("text", in: ownerObject).prefix(2)), ["Worded group", "Om gruppa."])
    }

    func testTwoGroupsShareTheSkeletonAndNothingElse() async throws {
        let first = try await makeOtherDefinition(slug: "first-group", displayName: "First group")
        let second = try await makeOtherDefinition(slug: "second-group", displayName: "Second group")
        for surface in GroupSurface.allCases {
            let a = try GroupSurfaceConfiguration.make(surface, for: first)
            let b = try GroupSurfaceConfiguration.make(surface, for: second)
            XCTAssertEqual(a.cellReferences?.map(\.endpoint), [endpoint(surface, first.names)])
            XCTAssertEqual(b.cellReferences?.map(\.endpoint), [endpoint(surface, second.names)])
            XCTAssertEqual(first.names.groupEndpoint, "cell:///Group-first-group")
            // The same words for both, but for the group's own name.
            let aData = try GroupSurfaceConfiguration.skeletonData(surface, for: first)
            let bData = try GroupSurfaceConfiguration.skeletonData(surface, for: second)
            XCTAssertEqual(
                String(decoding: aData, as: UTF8.self).replacingOccurrences(of: "First group", with: "Second group"),
                String(decoding: bData, as: UTF8.self)
            )
            XCTAssertFalse(String(decoding: aData, as: UTF8.self).contains("Second group"))
        }
        XCTAssertTrue(String(decoding: try GroupSurfaceConfiguration.skeletonData(.owner, for: first), as: UTF8.self)
            .contains("\"text\": \"First group\""))
    }

    // MARK: Text

    func testEveryTextCodeIsShownOnceOnItsSurface() throws {
        let surfaceCodes = GroupMessageCode.allCases.filter { $0.surface != nil }
        XCTAssertEqual(GroupSurface.allCases.flatMap(\.codes), surfaceCodes)
        XCTAssertEqual(surfaceCodes.count, 31)
        for surface in GroupSurface.allCases {
            XCTAssertEqual(surface.titleCode.surface, surface)
            let template = GroupSurfaceConfiguration.template(of: surface)
            for code in surface.codes {
                XCTAssertEqual(template.components(separatedBy: "{{\(code.rawValue)}}").count - 1, 1, "\(code.rawValue) on \(surface)")
            }
            // No text is left in the skeleton itself: each text a person
            // reads is a code.
            let shown = ["text", "label", "placeholder"].flatMap { key in
                strings(key, in: (try? JSONSerialization.jsonObject(with: Data(template.utf8))) as Any)
            }
            XCTAssertEqual(shown.count, surface.codes.count, "\(surface)")
            for text in shown {
                XCTAssertTrue(text.hasPrefix("{{") && text.hasSuffix("}}"), "\(surface): \(text) is in the skeleton itself")
            }
        }
        // The cell's own sentences are not on the surface, and only the two
        // titles may name the group.
        for code in GroupMessageCode.allCases where code.surface != nil {
            XCTAssertEqual(code.placeholders, [.ownerTitle, .newRoleTitle].contains(code) ? ["group"] : [], code.rawValue)
            XCTAssertTrue(code.requiredPlaceholders.isEmpty, code.rawValue)
            XCTAssertFalse(code.isDatePattern || code.isSeparator, code.rawValue)
        }
        // The fixture group's definition words every code of every surface.
        XCTAssertTrue(Set(surfaceCodes).isSubset(of: Set(try fixtureDefinition().messages.sentences.keys)))
    }

    func testSurfaceTextRefusesWhatASurfaceCouldNotShow() throws {
        func refusal(_ texts: [String: String]) -> GroupMessageTableError? {
            do {
                _ = try GroupMessageTable(validating: texts)
                return nil
            } catch {
                return error as? GroupMessageTableError
            }
        }
        XCTAssertEqual(refusal(["owner.colour": "red"]), .unknownCode)
        XCTAssertEqual(refusal(["owner.title": " \n"]), .emptySentence(.ownerTitle))
        XCTAssertEqual(refusal(["owner.about": String(repeating: "a", count: 401)]), .sentenceTooLong(.ownerAbout))
        XCTAssertNil(refusal(["owner.about": String(repeating: "a", count: 400)]))
        XCTAssertEqual(refusal(["owner.about": "line\nbreak"]), .unprintableCharacter(.ownerAbout))
        XCTAssertEqual(refusal(["owner.about": "right\u{202E}left"]), .unprintableCharacter(.ownerAbout))
        XCTAssertEqual(refusal(["new-role.title": "Role in {name}"]), .unknownPlaceholder(.newRoleTitle))
        XCTAssertEqual(refusal(["new-role.title": "Role in {group"]), .unknownPlaceholder(.newRoleTitle))
        XCTAssertEqual(refusal(["new-role.title": "{{owner.title}}"]), .unknownPlaceholder(.newRoleTitle))
        XCTAssertEqual(refusal(["owner.about": "About {group}"]), .unknownPlaceholder(.ownerAbout), "only a title names the group")
        XCTAssertNil(refusal(["new-role.title": "{group}: {group}"]))
        XCTAssertNil(refusal(["new-role.title": "Give a role"]), "a title need not name the group")

        // A definition carrying such a text is refused as a whole.
        XCTAssertThrowsError(try JSONDecoder().decode(GroupMessageTable.self, from: Data(#"{"owner.title":"{secret}"}"#.utf8))) { error in
            guard case Swift.DecodingError.dataCorrupted(let context) = error else {
                return XCTFail("not a data corruption: \(error)")
            }
            XCTAssertEqual(context.debugDescription, "unknown_placeholder")
        }
    }

    func testTextIsEscapedAndNeverReadAsAMarker() throws {
        let title = #"Say "{group}" \ ", "Text": 1 ] \u0041"#
        let about = #"Plain "quoted" \ ", "Text": 1 ] \u0041"#
        let messages = try GroupMessageTable(validating: ["owner.title": title, "owner.about": about])
        XCTAssertNil(
            try? GroupMessageTable(validating: ["owner.about": "Plain {{owner.journal.heading}}"]),
            "braces outside {group} are refused before they reach a skeleton"
        )
        let displayName = #"A "quoted" \ {{owner.about}} group"#
        let data = try GroupSurfaceConfiguration.skeletonData(.owner, displayName: displayName, messages: messages)
        let object = try JSONSerialization.jsonObject(with: data)
        let shown = strings("text", in: object)
        XCTAssertEqual(shown.first, title.replacingOccurrences(of: "{group}", with: displayName), "\(shown)")
        XCTAssertEqual(shown.dropFirst().first, about, "\(shown)")
        XCTAssertEqual(shown.filter { $0.contains(about) }.count, 1, "a name was read as a marker")
        // The skeleton around the text is untouched.
        XCTAssertEqual(
            try canonical(withoutTexts(object)),
            try canonical(withoutTexts(try JSONSerialization.jsonObject(with: try approved(.owner))))
        )
        XCTAssertNoThrow(try GroupSurfaceConfiguration.skeleton(.owner, displayName: displayName, messages: messages))
        XCTAssertEqual(GroupSurfaceConfiguration.jsonEscaped("a\u{01}b\tc"), #"a\u0001b\tc"#)
    }

    func testDisplayNameIsHeldToTheDefinitionRules() throws {
        let names = try GroupNames(validatingGroup: "SomeGroup", vault: "SomeVault")
        for bad in ["", " padded", "padded ", String(repeating: "x", count: GroupDefinition.maximumDisplayNameLength + 1), "a\u{0}b", "a\u{200B}b"] {
            for surface in GroupSurface.allCases {
                XCTAssertThrowsError(
                    try GroupSurfaceConfiguration.make(surface, names: names, displayName: bad, messages: .neutralEnglish),
                    "\(bad.debugDescription)"
                ) { error in
                    XCTAssertEqual(error as? GroupSurfaceError, .invalidDisplayName)
                }
            }
        }
        XCTAssertNoThrow(try GroupSurfaceConfiguration.make(
            .owner, names: names, displayName: String(repeating: "x", count: GroupDefinition.maximumDisplayNameLength),
            messages: .neutralEnglish
        ))
        XCTAssertEqual(GroupSurfaceError.invalidDisplayName.reasonCode, "invalid_display_name")
    }

    // MARK: The date field

    /// The hint in the date field of the new-role surface.
    private func dateHint(_ definition: GroupDefinition) throws -> String {
        let object = try JSONSerialization.jsonObject(with: try GroupSurfaceConfiguration.skeletonData(.newRole, for: definition))
        let field = try XCTUnwrap(textField(target: GroupEntityContract.label + ".newRole.validUntil.set", in: object))
        return try XCTUnwrap(field["placeholder"] as? String)
    }

    private func textField(target: String, in node: Any) -> [String: Any]? {
        if let list = node as? [Any] {
            return list.lazy.compactMap { self.textField(target: target, in: $0) }.first
        }
        guard let object = node as? [String: Any] else { return nil }
        if let field = object["TextField"] as? [String: Any], field["targetKeypath"] as? String == target {
            return field
        }
        return object.keys.sorted().lazy.compactMap { self.textField(target: target, in: object[$0] as Any) }.first
    }

    /// 30 June 2027, typed the way `hint` shows: each run of y, m or d
    /// filled in as long as the run is.
    private func typed(as hint: String) -> String {
        var out = ""
        var rest = Substring(hint)
        while let first = rest.first {
            let run = rest.prefix { $0 == first }
            switch (first, run.count) {
            case ("y", 4): out += "2027"
            case ("y", 2): out += "27"
            case ("m", 2): out += "06"
            case ("m", 1): out += "6"
            case ("d", _): out += "30"
            default: out += run
            }
            rest = rest.dropFirst(run.count)
        }
        return out
    }

    func testDateHintIsADateTheGroupTakes() async throws {
        // A group that sets its date pattern and leaves the hint to CellBase
        // shows its own pattern, and a date typed that way is taken.
        for pattern in ["dd.MM.yyyy", "yyyy-MM-dd", "MM/dd/yyyy", "d.M.yyyy"] {
            let definition = try await makeOtherDefinition(
                messages: try GroupMessageTable(validating: ["format.date": pattern])
            )
            let hint = try dateHint(definition)
            XCTAssertEqual(hint, pattern.lowercased())
            let date = typed(as: hint)
            let until = try XCTUnwrap(GroupEntityCell.validUntilISO(date, definition: definition), "\(pattern): \(date) is refused")
            XCTAssertEqual(GroupDefinition.date(until), ISO8601DateFormatter().date(from: "2027-06-30T23:59:59Z"), pattern)
        }
        // The neutral table's hint is the neutral pattern.
        let neutral = try await makeOtherDefinition()
        XCTAssertEqual(try dateHint(neutral), GroupMessageCode.newRoleValidUntilPlaceholder.neutralEnglish)
        XCTAssertNotNil(GroupEntityCell.validUntilISO(typed(as: try dateHint(neutral)), definition: neutral))
        // A group that words the hint shows its own words.
        let fixture = try fixtureDefinition()
        XCTAssertEqual(try dateHint(fixture), "dd.mm.åååå")
        XCTAssertEqual(fixture.messages.pattern(for: .dateFormat), "dd.MM.yyyy")
        XCTAssertNotNil(GroupEntityCell.validUntilISO("30.06.2027", definition: fixture))
    }
}
