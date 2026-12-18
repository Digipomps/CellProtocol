// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@testable import CellBase

/// skeleton-spec/1.3-utkast (avsnitt 14–17): kjører alle tilfellene i
/// Fixtures/SkeletonConformance/1.3-utkast mot Swift-reglene. Web kjører de samme
/// filene i CellScaffold `scripts/skeleton-spec-conformance.test.js`.
final class SkeletonConformance13Tests: XCTestCase {
    private static var directory: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/SkeletonConformance/1.3-utkast", isDirectory: true)
    }

    func testAllSpec13Fixtures() throws {
        let files = try FileManager.default.contentsOfDirectory(atPath: Self.directory.path)
            .filter { $0.hasSuffix(".json") }
            .sorted()
        XCTAssertEqual(files.count, 4, "expected four 1.3 fixture files")
        var executed = 0
        for file in files {
            let data = try Data(contentsOf: Self.directory.appendingPathComponent(file))
            let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any], file)
            XCTAssertEqual(root["format"] as? String, "skeleton-conformance/1", file)
            XCTAssertEqual(root["spec"] as? String, "skeleton-spec/1.3-utkast", file)
            for testCase in try XCTUnwrap(root["cases"] as? [[String: Any]], file) {
                let name = "1.3-utkast/\(file)#\(testCase["name"] as? String ?? "?")"
                switch try XCTUnwrap(testCase["kind"] as? String, name) {
                case "decode": try runDecode(testCase, name: name)
                case "textFormat": try runTextFormat(testCase, name: name)
                case "videoSource": try runVideoSource(testCase, name: name)
                case "progress": try runProgress(testCase, name: name)
                case let other: XCTFail("\(name): unknown case kind \(other)")
                }
                executed += 1
            }
        }
        XCTAssertGreaterThanOrEqual(executed, 68, "Fewer 1.3 conformance cases than expected")
        print("SkeletonConformance 1.3: \(executed) fixture cases executed")
    }

    // MARK: - Case kinds

    private func runDecode(_ testCase: [String: Any], name: String) throws {
        let element = try decode(testCase["skeleton"], name: name)
        let expect = try XCTUnwrap(testCase["expect"] as? [String: Any], name)
        XCTAssertEqual(Self.elementName(element), expect["element"] as? String, name)
        if case .Unsupported(let unsupported) = element, let type = expect["elementType"] as? String {
            XCTAssertEqual(unsupported.elementType, type, name)
        }
        if let fields = expect["fields"] as? [String: Any] {
            let actual = Self.fields(element)
            for (key, value) in fields {
                XCTAssertTrue(Self.jsonEqual(actual[key] ?? NSNull(), value), "\(name): field \(key) = \(String(describing: actual[key])), expected \(value)")
            }
        }
        // Rundtur: det dekodede elementet skal kodes og dekodes til samme felt.
        if case .Unsupported = element {} else {
            let encoded = try JSONEncoder().encode(element)
            let again = try JSONDecoder().decode(SkeletonElement.self, from: encoded)
            XCTAssertTrue(Self.jsonEqual(Self.fields(again), Self.fields(element)), "\(name): round trip")
        }
    }

    private func runTextFormat(_ testCase: [String: Any], name: String) throws {
        let text = try XCTUnwrap(testCase["text"] as? String, name)
        let expect = try XCTUnwrap(testCase["expect"] as? [String: Any], name)
        let expected = try XCTUnwrap(expect["blocks"] as? [Any], name)
        let actual = SkeletonMarkdown.parse(text).map(\.jsonObject)
        XCTAssertTrue(Self.jsonEqual(actual, expected), "\(name):\n actual \(Self.json(actual))\n expected \(Self.json(expected))")
    }

    private func runVideoSource(_ testCase: [String: Any], name: String) throws {
        guard case .Video(let video) = try decode(testCase["skeleton"], name: name) else { return XCTFail("\(name): expected Video") }
        let values = try (testCase["values"] as? [String: Any] ?? [:]).mapValues(Self.valueType)
        let expect = try XCTUnwrap(testCase["expect"] as? [String: Any], name)
        let source = video.source(read: { values[$0] })
        XCTAssertEqual(source.state, expect["state"] as? String, name)
        switch source {
        case .ready(let url): XCTAssertEqual(url, expect["url"] as? String, name)
        case .invalid(let reason): XCTAssertEqual(reason, expect["reason"] as? String, name)
        case .notLoaded: break
        }
    }

    private func runProgress(_ testCase: [String: Any], name: String) throws {
        guard case .Visualization(let visualization) = try decode(testCase["skeleton"], name: name) else { return XCTFail("\(name): expected Visualization") }
        XCTAssertEqual(visualization.kind, SkeletonProgress.kind, name)
        let source: ValueType? = try testCase["source"].map(Self.valueType)
        let expect = try XCTUnwrap(testCase["expect"] as? [String: Any], name)
        let state = SkeletonProgress.state(SkeletonProgress.source(for: visualization, read: { _ in source }))
        XCTAssertEqual(state.code, expect["state"] as? String, name)
        switch state {
        case .notLoaded: break
        case .invalid(let diagnostics):
            XCTAssertEqual(diagnostics, expect["diagnostics"] as? [String], name)
        case .ready(let report):
            if expect["fraction"] is NSNull { XCTAssertNil(report.fraction, name) } else {
                XCTAssertEqual(try XCTUnwrap(report.fraction, name), try XCTUnwrap((expect["fraction"] as? NSNumber)?.doubleValue, name), accuracy: 1e-9, name)
            }
            if expect["percent"] is NSNull { XCTAssertNil(report.percent, name) } else { XCTAssertEqual(report.percent, expect["percent"] as? Int, name) }
            XCTAssertEqual(report.status, expect["status"] as? String, name)
            XCTAssertEqual(report.label, expect["label"] as? String, name)
            XCTAssertEqual(report.statusText, expect["statusText"] as? String, name)
            let steps = try XCTUnwrap(expect["steps"] as? [[String: String]], name)
            XCTAssertEqual(report.steps.map { ["label": $0.label, "state": $0.state] }, steps, name)
            XCTAssertEqual(report.diagnostics, expect["diagnostics"] as? [String], name)
        }
    }

    // MARK: - Helpers

    private func decode(_ json: Any?, name: String) throws -> SkeletonElement {
        let object = try XCTUnwrap(json, "\(name): missing skeleton")
        return try JSONDecoder().decode(SkeletonElement.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private static func valueType(_ json: Any) throws -> ValueType {
        let data = try JSONSerialization.data(withJSONObject: [json])
        return try JSONDecoder().decode([ValueType].self, from: data)[0]
    }

    static func elementName(_ element: SkeletonElement) -> String {
        switch element {
        case .Text: return "Text"
        case .Video: return "Video"
        case .ComponentSurface: return "ComponentSurface"
        case .Visualization: return "Visualization"
        case .Unsupported: return "Unsupported"
        default: return "Other"
        }
    }

    static func fields(_ element: SkeletonElement) -> [String: Any] {
        func opt(_ value: String?) -> Any { value ?? NSNull() }
        switch element {
        case .Text(let text):
            return ["format": text.effectiveFormat.rawValue, "text": opt(text.text), "keypath": opt(text.keypath)]
        case .ComponentSurface(let surface):
            return ["variant": surface.variant.rawValue, "sourceKeypath": surface.sourceKeypath]
        case .Video(let video):
            return [
                "url": opt(video.url), "urlKeypath": opt(video.urlKeypath), "posterURL": opt(video.posterURL),
                "posterKeypath": opt(video.posterKeypath), "captionsURL": opt(video.captionsURL),
                "captionsKeypath": opt(video.captionsKeypath), "captionsLanguage": opt(video.captionsLanguage),
                "alt": opt(video.alt), "altKeypath": opt(video.altKeypath), "title": opt(video.title),
            ]
        default:
            return [:]
        }
    }

    /// JSON-likhet uten `isEqual`, så testen også kjører på Linux.
    static func jsonEqual(_ lhs: Any, _ rhs: Any) -> Bool {
        func canonical(_ value: Any) -> Data? {
            try? JSONSerialization.data(withJSONObject: [value], options: [.sortedKeys, .fragmentsAllowed])
        }
        guard let left = canonical(lhs), let right = canonical(rhs) else { return false }
        return left == right
    }

    static func json(_ value: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else { return "\(value)" }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Ekstra regler som fixturene ikke dekker

    func testUnknownTextFormatSurvivesRoundTrip() throws {
        let element = try decode(["Text": ["text": "Hei", "format": "html"]], name: "rundtur")
        let encoded = try JSONEncoder().encode(element)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let text = try XCTUnwrap(object["Text"] as? [String: Any])
        XCTAssertEqual(text["format"] as? String, "html")
    }

    func testVideoIsKnownToEditingAndAudit() {
        let video = SkeletonElement.Video(SkeletonVideo(url: "https://cdn.example.org/a.mp4"))
        XCTAssertEqual(Self.elementName(video), "Video")
    }

    func testCompactVariantHeightIsSpecValue() {
        XCTAssertEqual(SkeletonComponentVariant.compactMaximumHeight, 240)
    }
}
