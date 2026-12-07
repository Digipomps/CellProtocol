import XCTest
@testable import CellBase

/// Runs the shared conformance fixtures for the purpose notation, and checks that the values compiled into
/// `PurposeRefNotation` are the same as the rule file. Both JSON files are copies from
/// CellProtocolDocuments/Book; copy them again when the rule changes.
final class PurposeRefNotationTests: XCTestCase {
    private var fixtureDirectory: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/PurposeNotation", isDirectory: true)
    }

    private func loadJSON(_ name: String) throws -> [String: Any] {
        let data = try Data(contentsOf: fixtureDirectory.appendingPathComponent(name))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func decodeNodes(_ value: Any?) throws -> [PurposeRefNotation.Node] {
        let data = try JSONSerialization.data(withJSONObject: value ?? [])
        return try JSONDecoder().decode([PurposeRefNotation.Node].self, from: data)
    }

    func testCompiledRuleMatchesRuleFile() throws {
        let rule = try loadJSON("haven_purpose_notation_v1.json")
        let ref = try XCTUnwrap(rule["ref"] as? [String: Any])
        XCTAssertEqual(ref["scheme"] as? String, PurposeRefNotation.scheme)
        XCTAssertEqual(ref["maxLength"] as? Int, PurposeRefNotation.maxLength)
        XCTAssertEqual(ref["maxLengthUnit"] as? String, "unicodeScalars",
                       "checkSyntax counts unicodeScalars; change both together.")
        XCTAssertEqual(Set(ref["reservedFirstSegments"] as? [String] ?? []), PurposeRefNotation.reservedFirstSegments)
        XCTAssertEqual(Set((ref["specialRefs"] as? [String: Any] ?? [:]).keys), PurposeRefNotation.specialRefs)
        XCTAssertEqual(ref["pattern"] as? String,
                       "^purpose://[a-z0-9]+(?:-[a-z0-9]+)*(?:\\.[a-z0-9]+(?:-[a-z0-9]+)*)*$",
                       "The pattern changed; update PurposeRefNotation.checkSyntax and this assertion together.")
        let scope = try XCTUnwrap(rule["scope"] as? [String: Any])
        XCTAssertEqual(scope["values"] as? [String], PurposeRefNotation.scopeValues)
        let names = (scope["names"] as? [String: [String]] ?? [:]).mapValues(Set.init)
        XCTAssertEqual(names, PurposeRefNotation.scopeNames)
        let status = try XCTUnwrap(rule["status"] as? [String: Any])
        XCTAssertEqual(Set(status["values"] as? [String] ?? []), PurposeRefNotation.statusValues)
        let registry = try XCTUnwrap(rule["registry"] as? [String: Any])
        XCTAssertEqual(registry["rootRef"] as? String, PurposeRefNotation.rootRef)
    }

    func testNormalizeFixtures() throws {
        let fixtures = try loadJSON("haven_purpose_notation_v1.fixtures.json")
        let notation = PurposeRefNotation(nodes: try decodeNodes(fixtures["registry"]),
                                          commonsMap: fixtures["commons"] as? [String: String] ?? [:])
        let cases = try XCTUnwrap(fixtures["normalize"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(cases.count, 18)
        for testCase in cases {
            let input = try XCTUnwrap(testCase["input"] as? String)
            if let expected = testCase["ref"] as? String {
                XCTAssertEqual(try notation.normalize(input), expected, "input \(input)")
            } else {
                let expectedCode = try XCTUnwrap(testCase["error"] as? String)
                XCTAssertThrowsError(try notation.normalize(input), "input \(input)") { error in
                    XCTAssertEqual((error as? PurposeRefNotationError)?.code.rawValue, expectedCode, "input \(input)")
                }
            }
        }
    }

    /// The `syntax` section: `checkSyntax` alone, no trimming, no legacy rewrite, no registry.
    func testSyntaxFixtures() throws {
        let fixtures = try loadJSON("haven_purpose_notation_v1.fixtures.json")
        let cases = try XCTUnwrap(fixtures["syntax"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(cases.count, 20)
        for testCase in cases {
            let input = try XCTUnwrap(testCase["input"] as? String)
            let error = PurposeRefNotation.checkSyntax(input)
            if testCase["ok"] as? Bool == true {
                XCTAssertNil(error, "input \(input)")
                XCTAssertTrue(PurposeRefNotation.isValid(input), "input \(input)")
            } else {
                let expectedCode = try XCTUnwrap(testCase["error"] as? String, "input \(input)")
                XCTAssertEqual(error?.code.rawValue, expectedCode, "input \(input)")
                XCTAssertFalse(PurposeRefNotation.isValid(input), "input \(input)")
            }
        }
    }

    /// 60 × "e" + combining acute is 120 scalars but 60 characters: too long, because length counts scalars.
    func testLengthCountsUnicodeScalarsNotCharacters() {
        let ref = "purpose://" + String(repeating: "e\u{0301}", count: 60)
        XCTAssertEqual(ref.count, 70)
        XCTAssertEqual(PurposeRefNotation.checkSyntax(ref)?.code, .tooLong)
    }

    func testValidateNodeFixtures() throws {
        let fixtures = try loadJSON("haven_purpose_notation_v1.fixtures.json")
        let notation = PurposeRefNotation(nodes: try decodeNodes(fixtures["registry"]))
        let cases = try XCTUnwrap(fixtures["validateNode"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(cases.count, 11)
        for testCase in cases {
            let name = try XCTUnwrap(testCase["name"] as? String)
            let node = try XCTUnwrap(try decodeNodes([testCase["node"] as Any]).first)
            let valid = try XCTUnwrap(testCase["valid"] as? Bool)
            let errors = notation.validate(node: node)
            XCTAssertEqual(errors.isEmpty, valid, "\(name): \(errors)")
        }
    }

    func testEmptyRegistryAppliesOnlySyntaxAndLegacyForms() throws {
        let notation = PurposeRefNotation()
        XCTAssertEqual(try notation.normalize("purpose://candidate.some.thing"), "purpose://some.thing")
        XCTAssertEqual(try notation.normalize("purpose://anything.valid"), "purpose://anything.valid")
        XCTAssertThrowsError(try notation.normalize("purpose://Bad/Form"))
    }
}
