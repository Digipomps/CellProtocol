// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
@testable import CellBase

// The owner surface built from a group's names (design §3.2, §9, step 23).
//   Informasjonssystemer gets the approved files, byte for byte
//                                          testFixtureGroupGetsTheApprovedSkeletonsByteForByte
//   the configuration carries them, bound to the group cell only
//                                          testFixtureGroupConfigurationCarriesTheApprovedSkeleton
//   another group's surface references only its own cells
//                                          testAnotherGroupsSurfaceReferencesOnlyItsOwnCells
//   two groups in one process, one skeleton
//                                          testTwoGroupsShareTheSkeletonAndNothingElse
//   every text is data, shown once         testEveryTextCodeIsShownOnceOnItsSurface
//   a text is validated                    testSurfaceTextRefusesWhatASurfaceCouldNotShow
//   a text is never a pattern or JSON      testTextIsEscapedAndNeverReadAsAMarker
//   the display name is held to its rules  testDisplayNameIsHeldToTheDefinitionRules
final class GroupSurfaceConfigurationTests: GroupEntityPureTestCase {
    private let approvedFiles: [GroupSurface: String] = [.owner: "gruppe.v1.json", .newRole: "gi-rolle.v1.json"]

    private func fixtureDefinition() throws -> GroupDefinition {
        try GroupDefinition.decode(try Data(contentsOf: FixtureGroup.fixtureURL("group-definition.informasjonssystemer.json")))
    }

    private func fixtureText() throws -> GroupSurfaceText {
        try JSONDecoder().decode(
            GroupSurfaceText.self,
            from: try Data(contentsOf: FixtureGroup.fixtureURL("group-surface-text.informasjonssystemer.json"))
        )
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
        let definition = try fixtureDefinition()
        let text = try fixtureText()
        XCTAssertEqual(definition.names, FixtureGroup.names)
        for surface in GroupSurface.allCases {
            let built = try GroupSurfaceConfiguration.skeletonData(surface, displayName: definition.displayName, text: text)
            let expected = try approved(surface)
            XCTAssertEqual(
                built, expected,
                "\(surface): the built skeleton is not \(approvedFiles[surface]!). Built:\n\(String(decoding: built, as: UTF8.self))"
            )
        }
    }

    func testFixtureGroupConfigurationCarriesTheApprovedSkeleton() throws {
        let definition = try fixtureDefinition()
        let text = try fixtureText()
        for surface in GroupSurface.allCases {
            let configuration = try GroupSurfaceConfiguration.make(surface, for: definition, text: text)
            XCTAssertEqual(configuration.cellReferences?.map(\.endpoint), [FixtureGroup.endpoint])
            XCTAssertEqual(configuration.cellReferences?.map(\.label), [GroupEntityContract.label])
            XCTAssertEqual(configuration.cellReferences?.map(\.subscribeFeed), [true])
            XCTAssertNil(configuration.discovery, "an owner surface is not one anybody finds")

            // The skeleton the configuration carries says what the approved
            // file says, also after a round trip through the type. The type
            // gives each Picker an id and an empty element list; that is all
            // it adds, and it drops nothing.
            XCTAssertEqual(try carried(configuration), try json(try approved(surface)), "\(surface)")
            let again = try JSONDecoder().decode(CellConfiguration.self, from: try JSONEncoder().encode(configuration))
            XCTAssertEqual(try carried(again), try json(try approved(surface)))
            XCTAssertEqual(again.cellReferences?.map(\.endpoint), [FixtureGroup.endpoint])
        }
        XCTAssertEqual(
            try GroupSurfaceConfiguration.make(.owner, for: definition, text: text).name,
            FixtureGroup.displayName
        )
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
            XCTAssertEqual(configuration.cellReferences?.first?.endpoint, other.names.groupEndpoint)
            XCTAssertEqual(configuration.cellReferences?.first?.label, GroupEntityContract.label)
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
            // label, and the label is bound to the group's own cell.
            let skeleton = withoutPickerDefaults(
                try JSONSerialization.jsonObject(with: try JSONEncoder().encode(XCTUnwrap(configuration.skeleton)))
            )
            let paths = rootKeypaths(in: skeleton)
            XCTAssertFalse(paths.isEmpty)
            for path in paths {
                XCTAssertTrue(path.hasPrefix(GroupEntityContract.label + "."), "\(surface): \(path) is not read through the group label")
            }

            // And it is the approved skeleton, with other words.
            XCTAssertEqual(
                try canonical(withoutTexts(skeleton)),
                try canonical(withoutTexts(try JSONSerialization.jsonObject(with: try approved(surface)))),
                "\(surface): another group gets another skeleton"
            )
            XCTAssertEqual(configuration.name, GroupSurfaceText.neutralEnglish.text(
                surface == .owner ? .ownerTitle : .newRoleTitle, displayName: other.displayName
            ))
        }
    }

    func testTwoGroupsShareTheSkeletonAndNothingElse() async throws {
        let first = try await makeOtherDefinition(slug: "first-group", displayName: "First group")
        let second = try await makeOtherDefinition(slug: "second-group", displayName: "Second group")
        for surface in GroupSurface.allCases {
            let a = try GroupSurfaceConfiguration.make(surface, for: first)
            let b = try GroupSurfaceConfiguration.make(surface, for: second)
            XCTAssertEqual(a.cellReferences?.map(\.endpoint), ["cell:///Group-first-group"])
            XCTAssertEqual(b.cellReferences?.map(\.endpoint), ["cell:///Group-second-group"])
            // The same words for both, but for the group's own name.
            let aData = try GroupSurfaceConfiguration.skeletonData(surface, displayName: first.displayName)
            let bData = try GroupSurfaceConfiguration.skeletonData(surface, displayName: second.displayName)
            XCTAssertEqual(
                String(decoding: aData, as: UTF8.self).replacingOccurrences(of: "First group", with: "Second group"),
                String(decoding: bData, as: UTF8.self)
            )
            XCTAssertFalse(String(decoding: aData, as: UTF8.self).contains("Second group"))
        }
        XCTAssertTrue(String(decoding: try GroupSurfaceConfiguration.skeletonData(.owner, displayName: "First group"), as: UTF8.self)
            .contains("\"text\": \"First group\""))
    }

    // MARK: Text

    func testEveryTextCodeIsShownOnceOnItsSurface() throws {
        XCTAssertEqual(Set(GroupSurface.allCases.flatMap(\.codes)), Set(GroupSurfaceTextCode.allCases))
        for surface in GroupSurface.allCases {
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
        // The neutral English text passes its own rules, and so does the
        // fixture group's, which words every code.
        let neutral = Dictionary(uniqueKeysWithValues: GroupSurfaceTextCode.allCases.map { ($0.rawValue, $0.neutralEnglish) })
        XCTAssertNoThrow(try GroupSurfaceText(validating: neutral))
        XCTAssertEqual(Set(try fixtureText().texts.keys), Set(GroupSurfaceTextCode.allCases))
        XCTAssertEqual(GroupSurfaceText.neutralEnglish, GroupSurfaceText())
    }

    func testSurfaceTextRefusesWhatASurfaceCouldNotShow() throws {
        func refusal(_ texts: [String: String]) -> GroupSurfaceTextError? {
            do {
                _ = try GroupSurfaceText(validating: texts)
                return nil
            } catch {
                return error as? GroupSurfaceTextError
            }
        }
        XCTAssertEqual(refusal(["owner.colour": "red"]), .unknownCode)
        XCTAssertEqual(refusal(["owner.title": " \n"]), .emptyText(.ownerTitle))
        XCTAssertEqual(refusal(["owner.about": String(repeating: "a", count: 401)]), .textTooLong(.ownerAbout))
        XCTAssertNil(refusal(["owner.about": String(repeating: "a", count: 400)]))
        XCTAssertEqual(refusal(["owner.about": "line\nbreak"]), .unprintableCharacter(.ownerAbout))
        XCTAssertEqual(refusal(["owner.about": "right\u{202E}left"]), .unprintableCharacter(.ownerAbout))
        XCTAssertEqual(refusal(["new-role.title": "Role in {name}"]), .unknownPlaceholder(.newRoleTitle))
        XCTAssertEqual(refusal(["new-role.title": "Role in {group"]), .unknownPlaceholder(.newRoleTitle))
        XCTAssertEqual(refusal(["new-role.title": "{{owner.title}}"]), .unknownPlaceholder(.newRoleTitle))
        XCTAssertNil(refusal(["new-role.title": "{group}: {group}"]))

        // Decoding validates, with the reason code and nothing from the file.
        XCTAssertThrowsError(try JSONDecoder().decode(GroupSurfaceText.self, from: Data(#"{"owner.title":"{secret}"}"#.utf8))) { error in
            guard case Swift.DecodingError.dataCorrupted(let context) = error else {
                return XCTFail("not a data corruption: \(error)")
            }
            XCTAssertEqual(context.debugDescription, "unknown_placeholder")
        }
        let text = try fixtureText()
        XCTAssertEqual(try JSONDecoder().decode(GroupSurfaceText.self, from: try JSONEncoder().encode(text)), text)
    }

    func testTextIsEscapedAndNeverReadAsAMarker() throws {
        let tricky = #"Say "{group}" \ ", "Text": 1 ] \u0041"#
        let text = try GroupSurfaceText(validating: [
            "owner.about": tricky,
            "owner.journal.heading": "{group}",
        ])
        let displayName = #"A "quoted" \ {{owner.about}} group"#
        let data = try GroupSurfaceConfiguration.skeletonData(.owner, displayName: displayName, text: text)
        let object = try JSONSerialization.jsonObject(with: data)
        let shown = strings("text", in: object)
        XCTAssertTrue(shown.contains(tricky.replacingOccurrences(of: "{group}", with: displayName)), "\(shown)")
        XCTAssertEqual(shown.filter { $0 == displayName }.count, 2, "the title and the journal heading show the name as it is")
        XCTAssertFalse(shown.contains(GroupSurfaceTextCode.ownerAbout.neutralEnglish), "a name was read as a marker")
        // The skeleton around the text is untouched.
        XCTAssertEqual(
            try canonical(withoutTexts(object)),
            try canonical(withoutTexts(try JSONSerialization.jsonObject(with: try approved(.owner))))
        )
        XCTAssertNoThrow(try GroupSurfaceConfiguration.skeleton(.owner, displayName: displayName, text: text))
        XCTAssertEqual(GroupSurfaceConfiguration.jsonEscaped("a\u{01}b\tc"), #"a\u0001b\tc"#)
    }

    func testDisplayNameIsHeldToTheDefinitionRules() throws {
        let names = try GroupNames(validatingGroup: "SomeGroup", vault: "SomeVault")
        for bad in ["", " padded", "padded ", String(repeating: "x", count: GroupDefinition.maximumDisplayNameLength + 1), "a\u{0}b", "a\u{200B}b"] {
            for surface in GroupSurface.allCases {
                XCTAssertThrowsError(try GroupSurfaceConfiguration.make(surface, names: names, displayName: bad), "\(bad.debugDescription)") { error in
                    XCTAssertEqual(error as? GroupSurfaceTextError, .invalidDisplayName)
                }
            }
        }
        XCTAssertNoThrow(try GroupSurfaceConfiguration.make(.owner, names: names, displayName: String(repeating: "x", count: GroupDefinition.maximumDisplayNameLength)))
    }
}
