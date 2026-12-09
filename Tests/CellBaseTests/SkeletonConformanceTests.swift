// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@testable import CellBase

/// Runs every conformance fixture in Fixtures/SkeletonConformance against the
/// Swift implementation. The fixture format is documented in
/// Docs/SkeletonSpec/SKELETON-SPEC.md ("Samsvarsfixtures") so that web and
/// Kotlin runners can execute the same files.
final class SkeletonConformanceTests: XCTestCase {
    private static let tolerance = 1e-9

    private static var fixtureDirectory: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/SkeletonConformance", isDirectory: true)
    }

    private struct Fixture {
        let file: String
        let section: String
        let cases: [[String: Any]]
    }

    private func loadFixtures() throws -> [Fixture] {
        let files = try FileManager.default.contentsOfDirectory(atPath: Self.fixtureDirectory.path)
            .filter { $0.hasSuffix(".json") }
            .sorted()
        XCTAssertFalse(files.isEmpty, "No conformance fixtures found")
        return try files.map { file in
            let data = try Data(contentsOf: Self.fixtureDirectory.appendingPathComponent(file))
            let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any], file)
            XCTAssertEqual(root["format"] as? String, "skeleton-conformance/1", file)
            XCTAssertEqual(root["spec"] as? String, "skeleton-spec/1.1-utkast", file)
            return Fixture(
                file: file,
                section: root["section"] as? String ?? "",
                cases: try XCTUnwrap(root["cases"] as? [[String: Any]], file)
            )
        }
    }

    func testAllConformanceFixtures() throws {
        var executed = 0
        for fixture in try loadFixtures() {
            for testCase in fixture.cases {
                let name = "\(fixture.file)#\(testCase["name"] as? String ?? "?")"
                let kind = try XCTUnwrap(testCase["kind"] as? String, name)
                switch kind {
                case "decode": try runDecode(testCase, name: name)
                case "confirm": try runConfirm(testCase, name: name)
                case "source": try runSource(testCase, name: name)
                case "chartAxis": try runChartAxis(testCase, name: name)
                default: XCTFail("\(name): unknown case kind \(kind)")
                }
                executed += 1
            }
        }
        XCTAssertGreaterThanOrEqual(executed, 130, "Fewer conformance cases than expected")
        print("SkeletonConformance: \(executed) fixture cases executed")
    }

    // MARK: - Case kinds

    private func runDecode(_ testCase: [String: Any], name: String) throws {
        let element = try decodeElement(testCase["skeleton"], name: name)
        let expect = try XCTUnwrap(testCase["expect"] as? [String: Any], name)
        let expectedElement = try XCTUnwrap(expect["element"] as? String, name)
        XCTAssertEqual(Self.elementName(element), expectedElement, name)

        if case .Unsupported(let unsupported) = element, let type = expect["elementType"] as? String {
            XCTAssertEqual(unsupported.elementType, type, name)
        }
        if let children = expect["children"] as? [String] {
            guard case .VStack(let stack) = element else { return XCTFail("\(name): expected VStack") }
            XCTAssertEqual(stack.elements.map(Self.elementName), children, name)
        }
        if let fields = expect["fields"] as? [String: Any] {
            let actual = Self.normalizedFields(element)
            for (key, expected) in fields {
                XCTAssertTrue(Self.jsonEqual(actual[key] ?? NSNull(), expected), "\(name): field \(key) = \(String(describing: actual[key])), expected \(expected)")
            }
        }
        if let errors = expect["configurationErrors"] as? [String] {
            let context = try Self.context(testCase["context"], name: name)
            XCTAssertEqual((Self.rules(element)?.configurationErrors(context) ?? []).map(\.code), errors, name)
        }
    }

    private func runConfirm(_ testCase: [String: Any], name: String) throws {
        let element = try decodeElement(testCase["skeleton"], name: name)
        let expect = try XCTUnwrap(testCase["expect"] as? [String: Any], name)
        let candidate: String?
        if testCase["candidate"] is NSNull { candidate = nil } else { candidate = try XCTUnwrap(testCase["candidate"] as? String, name) }

        guard let rules = Self.rules(element) else { return XCTFail("\(name): confirm needs TimeInput or DateInput") }
        let result = rules.confirm(candidate, context: try Self.context(testCase["context"], name: name))

        let accepted = try XCTUnwrap(expect["accepted"] as? Bool, name)
        switch result {
        case .success(let confirmation):
            XCTAssertTrue(accepted, "\(name): accepted, expected \(expect["error"] ?? "?")")
            XCTAssertEqual(confirmation.targetKeypath, expect["target"] as? String, name)
            if expect["payload"] is NSNull {
                XCTAssertEqual(confirmation.payload, .null, name)
            } else {
                XCTAssertEqual(confirmation.payload, .string(try XCTUnwrap(expect["payload"] as? String, name)), name)
            }
        case .failure(let error):
            XCTAssertFalse(accepted, "\(name): refused with \(error.code)")
            XCTAssertEqual(error.code, expect["error"] as? String, name)
            if let codes = expect["configurationErrors"] as? [String] {
                guard case .configuration(let errors) = error else { return XCTFail("\(name): expected configuration") }
                XCTAssertEqual(errors.map(\.code), codes, name)
            }
        }
    }

    private func runSource(_ testCase: [String: Any], name: String) throws {
        let element = try decodeElement(testCase["skeleton"], name: name)
        let expect = try XCTUnwrap(testCase["expect"] as? [String: Any], name)
        let source: ValueType? = try testCase["source"].map { try Self.valueType($0) }
        // skeleton-spec 1.2, 2.4a: "sourceError" marks a failed read.
        let readError: SkeletonSourceReadError? = try (testCase["sourceError"] as? String).map {
            try XCTUnwrap(SkeletonSourceReadError(rawValue: $0), "\(name): unknown sourceError \($0)")
        }

        guard let rules = Self.rules(element) else { return XCTFail("\(name): source needs TimeInput or DateInput") }
        let state = rules.sourceState(source, readError: readError, context: try Self.context(testCase["context"], name: name))
        XCTAssertEqual(state.code, expect["state"] as? String, name)
        if case .valid(let value, let local) = state {
            XCTAssertEqual(value, expect["value"] as? String, name)
            XCTAssertEqual(local, expect["local"] as? String, "\(name) local")
        }
        if case .invalid(_, let reason) = state {
            XCTAssertEqual(reason.code, expect["reason"] as? String, name)
        }
    }

    /// skeleton-spec 1.2-utkast: the Swift renderer implements only the `source` cases of
    /// 1.2 (read errors, 2.4a). The other 1.2 kinds are checked by
    /// Docs/SkeletonSpec/tools/check_fixtures_1_2.py until a renderer implements them.
    func testSpec12SourceReadErrorCases() throws {
        let directory = Self.fixtureDirectory.appendingPathComponent("1.2-utkast", isDirectory: true)
        let data = try Data(contentsOf: directory.appendingPathComponent("source-read-error.json"))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(root["spec"] as? String, "skeleton-spec/1.2-utkast")
        let cases = try XCTUnwrap(root["cases"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(cases.count, 4)
        for testCase in cases {
            let name = "1.2-utkast/source-read-error.json#\(testCase["name"] as? String ?? "?")"
            XCTAssertEqual(testCase["kind"] as? String, "source", name)
            try runSource(testCase, name: name)
        }
    }

    private func runChartAxis(_ testCase: [String: Any], name: String) throws {
        let spec = try Self.valueType(testCase["spec"] ?? NSNull())
        let values = (testCase["values"] as? [Any] ?? []).compactMap { ($0 as? NSNumber)?.doubleValue }
        let expect = try XCTUnwrap(testCase["expect"] as? [String: Any], name)
        let axis = SkeletonChartAxis.resolve(spec: spec, values: values)

        XCTAssertEqual(axis.mode.rawValue, expect["mode"] as? String, name)
        XCTAssertEqual(axis.diagnostics.map(\.code), expect["diagnostics"] as? [String] ?? [], name)
        guard axis.mode == .fixed else { return }

        assertClose(axis.yMin, expect["yMin"], "\(name) yMin")
        assertClose(axis.yMax, expect["yMax"], "\(name) yMax")
        assertClose(axis.baseline, expect["baseline"], "\(name) baseline")
        XCTAssertEqual(axis.isTruncated, expect["truncated"] as? Bool, "\(name) truncated")
        let ticks = (expect["recommendedTicks"] as? [Any] ?? []).compactMap { ($0 as? NSNumber)?.doubleValue }
        XCTAssertEqual(axis.recommendedTicks.count, ticks.count, "\(name) ticks \(axis.recommendedTicks)")
        for (actual, expected) in zip(axis.recommendedTicks, ticks) {
            XCTAssertEqual(actual, expected, accuracy: Self.tolerance, "\(name) ticks")
        }
        for placement in expect["placements"] as? [[String: Any]] ?? [] {
            let value = try XCTUnwrap((placement["value"] as? NSNumber)?.doubleValue, name)
            let placed = try XCTUnwrap(axis.place(value), "\(name) place(\(value))")
            XCTAssertEqual(placed.rawValue, value, "\(name): raw value must be kept")
            assertClose(placed.position, placement["position"], "\(name) position(\(value))")
            XCTAssertEqual(placed.clip.rawValue, placement["clip"] as? String, "\(name) clip(\(value))")
        }
        for bar in expect["bars"] as? [[String: Any]] ?? [] {
            let value = try XCTUnwrap((bar["value"] as? NSNumber)?.doubleValue, name)
            let extent = try XCTUnwrap(axis.barExtent(value), "\(name) barExtent(\(value))")
            assertClose(extent.bottom, bar["bottom"], "\(name) bar(\(value)).bottom")
            assertClose(extent.top, bar["top"], "\(name) bar(\(value)).top")
        }
    }

    // MARK: - Non-fixture checks

    func testTemporalInputsRoundTripThroughJSON() throws {
        let time = SkeletonElement.TimeInput(SkeletonTimeInput(
            label: "Leggetid", keypath: "sleep.start", actionKeypath: "sleep.setStart",
            min: "06:00", max: "23:30", minKeypath: "sleep.earliest", maxKeypath: "sleep.latest",
            allowsEmpty: true, minuteStep: 15, timeZone: "user"
        ))
        let date = SkeletonElement.DateInput(SkeletonDateInput(
            label: "Dato", keypath: "sleep.date", min: "2024-01-01", maxKeypath: "plan.lastDay",
            allowsEmpty: false, timeZone: "floating"
        ))
        for element in [time, date] {
            let data = try JSONEncoder().encode(element)
            let decoded = try JSONDecoder().decode(SkeletonElement.self, from: data)
            XCTAssertEqual(decoded.id, element.id)
            XCTAssertEqual(Self.elementName(decoded), Self.elementName(element))
            XCTAssertTrue(Self.jsonEqual(Self.normalizedFields(decoded), Self.normalizedFields(element)))
        }
    }

    func testInstantArithmeticRoundTripsAcrossYears() throws {
        let oslo = try XCTUnwrap(TimeZone(identifier: "Europe/Oslo"))
        for text in ["1970-01-01T00:00:00Z", "2000-02-29T23:59:00Z", "2026-03-29T01:00:00Z", "2099-12-31T12:00:00Z", "1969-12-31T23:00:00Z"] {
            let seconds = try XCTUnwrap(SkeletonInstant.parseRFC3339(text), text)
            XCTAssertEqual(SkeletonInstant.formatUTC(seconds), text)
            let local = try XCTUnwrap(SkeletonInstant.local(seconds, in: oslo))
            let back = SkeletonInstant.instants(date: local.date, time: local.time, in: oslo)
            XCTAssertTrue(back.contains(seconds), text)
        }
    }

    func testTemporalInputsAreKnownToConfigurationCheck() {
        XCTAssertTrue(SkeletonConfigurationCheck.knownElementNames.contains("TimeInput"))
        XCTAssertTrue(SkeletonConfigurationCheck.knownElementNames.contains("DateInput"))
    }

    // MARK: - Helpers

    private func decodeElement(_ json: Any?, name: String) throws -> SkeletonElement {
        let object = try XCTUnwrap(json, "\(name): missing skeleton")
        let data = try JSONSerialization.data(withJSONObject: object)
        return try JSONDecoder().decode(SkeletonElement.self, from: data)
    }

    private static func valueType(_ json: Any) throws -> ValueType {
        let data = try JSONSerialization.data(withJSONObject: [json])
        let list = try JSONDecoder().decode([ValueType].self, from: data)
        return list[0]
    }

    private func assertClose(_ actual: Double?, _ expected: Any?, _ message: String) {
        guard let expected = (expected as? NSNumber)?.doubleValue else {
            return XCTFail("\(message): fixture has no number")
        }
        guard let actual else { return XCTFail("\(message): nil") }
        XCTAssertEqual(actual, expected, accuracy: Self.tolerance, message)
    }

    static func elementName(_ element: SkeletonElement) -> String {
        switch element {
        case .TimeInput: return "TimeInput"
        case .DateInput: return "DateInput"
        case .Unsupported: return "Unsupported"
        case .VStack: return "VStack"
        case .Text: return "Text"
        case .Visualization: return "Visualization"
        case .Picker: return "Picker"
        default: return "Other"
        }
    }

    static func rules(_ element: SkeletonElement) -> SkeletonTemporalRuleSet? {
        switch element {
        case .TimeInput(let input): return input.rules
        case .DateInput(let input): return input.rules
        default: return nil
        }
    }

    /// Fixture `context`: { values, userTimeZone (IANA), referenceDate }. Absent context =
    /// no bound values loaded and the UTC zone (cases without "user" mode never depend on it).
    static func context(_ json: Any?, name: String) throws -> SkeletonTemporalContext {
        let object = json as? [String: Any] ?? [:]
        var values: [String: ValueType] = [:]
        for (key, raw) in object["values"] as? [String: Any] ?? [:] {
            values[key] = try valueType(raw)
        }
        let zoneName = object["userTimeZone"] as? String ?? "UTC"
        let zone = try XCTUnwrap(TimeZone(identifier: zoneName), "\(name): unknown zone \(zoneName)")
        return SkeletonTemporalContext(values: values, userTimeZone: zone, referenceDate: object["referenceDate"] as? String)
    }

    /// The decoded model with defaults applied, as fixtures describe it.
    static func normalizedFields(_ element: SkeletonElement) -> [String: Any] {
        func opt(_ value: String?) -> Any { value ?? NSNull() }
        switch element {
        case .TimeInput(let input):
            return [
                "label": opt(input.label), "keypath": input.keypath, "actionKeypath": opt(input.actionKeypath),
                "confirmTarget": input.confirmTargetKeypath, "min": opt(input.min), "max": opt(input.max),
                "allowsEmpty": input.effectiveAllowsEmpty, "minuteStep": input.effectiveMinuteStep,
                "minKeypath": opt(input.minKeypath), "maxKeypath": opt(input.maxKeypath),
                "timeZone": opt(input.timeZone), "timeZoneMode": opt(input.rules.mode?.rawValue),
            ]
        case .DateInput(let input):
            return [
                "label": opt(input.label), "keypath": input.keypath, "actionKeypath": opt(input.actionKeypath),
                "confirmTarget": input.confirmTargetKeypath, "min": opt(input.min), "max": opt(input.max),
                "allowsEmpty": input.effectiveAllowsEmpty,
                "minKeypath": opt(input.minKeypath), "maxKeypath": opt(input.maxKeypath),
                "timeZone": opt(input.timeZone), "timeZoneMode": opt(input.rules.mode?.rawValue),
            ]
        default:
            return [:]
        }
    }

    static func jsonEqual(_ lhs: Any, _ rhs: Any) -> Bool {
        (lhs as AnyObject).isEqual(rhs as AnyObject)
    }
}
