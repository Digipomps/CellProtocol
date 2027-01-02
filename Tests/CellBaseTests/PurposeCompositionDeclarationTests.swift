// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
@testable import CellBase

/// test.compose.one-form and test.compose.evaluate in
/// PDD_perspective-i-butler-tolkning_2026-12-06: the runtime reads the
/// composition the register declares (Book 36) and has no notation of its own.
final class PurposeCompositionDeclarationTests: XCTestCase {

    private let members = ["purpose://a", "purpose://b", "purpose://c"]

    private func context(_ fulfilled: [(String, TimeInterval)]) -> PurposeCompositionEvaluationContext {
        PurposeCompositionEvaluationContext(
            evaluatedAt: 1_000,
            purposeResolutions: fulfilled.map { PurposeResolutionRecord(purposeRef: $0.0, resolvedAt: $0.1) }
        )
    }

    private func declaration(_ json: String) throws -> PurposeCompositionDeclaration {
        try JSONDecoder().decode(PurposeCompositionDeclaration.self, from: Data(json.utf8))
    }

    func testAllOfIsFulfilledOnlyWhenEveryMemberIs() throws {
        let composition = try PurposeComposition(declaration: declaration(#"{"kind":"allOf"}"#), members: members)
        XCTAssertEqual(composition, .allOf(members.map { .leaf($0) }))

        let partial = composition.evaluate(in: context([("purpose://a", 10), ("purpose://c", 20)]))
        XCTAssertEqual(partial.status, .partial)
        XCTAssertEqual(partial.missingPurposeRefs, ["purpose://b"])

        let done = composition.evaluate(in: context([("purpose://a", 10), ("purpose://b", 30), ("purpose://c", 20)]))
        XCTAssertEqual(done.status, .satisfied)
        XCTAssertEqual(done.completedAt, 30)
    }

    func testSequenceFollowsTheDefinedOrder() throws {
        let composition = try PurposeComposition(declaration: declaration(#"{"kind":"sequence"}"#), members: members)
        let inOrder = composition.evaluate(in: context([("purpose://a", 10), ("purpose://b", 20), ("purpose://c", 30)]))
        XCTAssertEqual(inOrder.status, .satisfied)

        let outOfOrder = composition.evaluate(in: context([("purpose://a", 30), ("purpose://b", 20), ("purpose://c", 40)]))
        XCTAssertNotEqual(outOfOrder.status, .satisfied)
        XCTAssertEqual(outOfOrder.blockingReason, "outOfOrderResolution")
    }

    func testAnyOfDefaultsToOneAndMinIsTheQuorum() throws {
        let one = try PurposeComposition(declaration: declaration(#"{"kind":"anyOf"}"#), members: members)
        XCTAssertEqual(one, .anyOf(members.map { .leaf($0) }))
        XCTAssertEqual(one.evaluate(in: context([("purpose://b", 10)])).status, .satisfied)
        XCTAssertEqual(one.evaluate(in: context([])).status, .unsatisfied)

        let two = try PurposeComposition(declaration: declaration(#"{"kind":"anyOf","min":2}"#), members: members)
        XCTAssertEqual(two, .atLeast(requiredCount: 2, children: members.map { .leaf($0) }))
        XCTAssertNotEqual(two.evaluate(in: context([("purpose://b", 10)])).status, .satisfied)
        XCTAssertEqual(two.evaluate(in: context([("purpose://b", 10), ("purpose://c", 20)])).status, .satisfied)
    }

    func testFirstOfIsSettledByTheFirstFulfilledMemberInOrder() throws {
        let composition = try PurposeComposition(declaration: declaration(#"{"kind":"firstOf"}"#), members: members)
        XCTAssertNil(composition.settledMember(in: context([])))
        XCTAssertEqual(composition.evaluate(in: context([])).status, .unsatisfied)

        let both = context([("purpose://c", 10), ("purpose://b", 20)])
        XCTAssertEqual(composition.evaluate(in: both).status, .satisfied)
        XCTAssertEqual(composition.settledMember(in: both), "purpose://b")
    }

    func testInvariantIsNotEvaluatedAtRuntime() throws {
        let invariant = try declaration(#"{"kind":"invariant","over":"purpose://x"}"#)
        XCTAssertThrowsError(try PurposeComposition(declaration: invariant, members: members)) { error in
            XCTAssertEqual(error as? PurposeCompositionDeclarationError, .notEvaluatedAtRuntime("invariant"))
        }
    }

    func testWhatTheRegisterRejectsIsRejectedHereToo() throws {
        func error(_ json: String, _ members: [String]) -> PurposeCompositionDeclarationError? {
            do {
                _ = try PurposeComposition(declaration: declaration(json), members: members)
                return nil
            } catch {
                return error as? PurposeCompositionDeclarationError
            }
        }
        XCTAssertEqual(error(#"{"kind":"nOf"}"#, members), .unknownKind("nOf"))
        XCTAssertEqual(error(#"{"kind":"allOf"}"#, []), .noMembers)
        XCTAssertEqual(error(#"{"kind":"anyOf","min":4}"#, members), .minOutOfRange(min: 4, members: 3))
        XCTAssertEqual(error(#"{"kind":"anyOf","min":0}"#, members), .minOutOfRange(min: 0, members: 3))
        XCTAssertEqual(error(#"{"kind":"allOf","min":2}"#, members), .unexpectedField(kind: "allOf", field: "min"))
        XCTAssertEqual(error(#"{"kind":"allOf","over":"purpose://x"}"#, members), .unexpectedField(kind: "allOf", field: "over"))
        XCTAssertEqual(error(#"{"kind":"allOf"}"#, ["purpose://a", "purpose://a"]), .duplicateMember("purpose://a"))
    }

    // MARK: - Parts elsewhere in the tree (Book 36 §3.7), shared fixtures

    private struct MembersFixtures: Decodable {
        struct Case: Decodable {
            var name: String
            var nodes: [PurposeCompositionNode]
            var composed: String
            var valid: Bool
            var leafStates: [String: String]?
            var expected: String?
        }
        var cases: [Case]
    }

    private func membersFixtures() throws -> MembersFixtures {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/PurposeComposition/haven_purpose_composition_members_v0.fixtures.json")
        return try JSONDecoder().decode(MembersFixtures.self, from: Data(contentsOf: url))
    }

    /// The same cases `purpose_composition.py` runs. A green leaf is a
    /// fulfilled purpose; a collection the register calls green is satisfied
    /// here, and one it calls red or unverified is not.
    func testSharedMembersFixturesAgreeWithTheRegister() throws {
        let fixtures = try membersFixtures()
        XCTAssertGreaterThanOrEqual(fixtures.cases.count, 12)
        for fixture in fixtures.cases {
            guard fixture.valid else {
                XCTAssertThrowsError(
                    try PurposeComposition.resolved(for: fixture.composed, in: fixture.nodes),
                    fixture.name
                ) { error in
                    XCTAssertNotNil(error as? PurposeCompositionDeclarationError, fixture.name)
                }
                continue
            }
            let composition = try PurposeComposition.resolved(for: fixture.composed, in: fixture.nodes)
            // A red measurement is evidence that the purpose was not fulfilled; no entry is no evidence.
            let records = (fixture.leafStates ?? [:]).sorted { $0.key < $1.key }.compactMap { ref, state in
                state == "green" || state == "red"
                    ? PurposeResolutionRecord(purposeRef: ref, status: state == "green" ? .succeeded : .failed, resolvedAt: 10) : nil
            }
            let evidence = PurposeCompositionEvaluationContext(evaluatedAt: 100, purposeResolutions: records)
            XCTAssertEqual(composition.evaluate(in: evidence).status == .satisfied, fixture.expected == "green", fixture.name)
            if fixture.name.contains("ikke") || fixture.name.hasPrefix("not") {
                let states: [PurposeCompositionVerdict: String] = [.fulfilled: "green", .refuted: "red", .unknown: "unverified"]
                XCTAssertEqual(states[composition.verdict(in: evidence)], fixture.expected, fixture.name)
            }
        }
    }

    func testMembersAreReadFromTheDeclarationAndChangeNoParent() throws {
        let nodes = [
            PurposeCompositionNode(purposeRef: "purpose://r"),
            PurposeCompositionNode(purposeRef: "purpose://r.a", parentRef: "purpose://r"),
            PurposeCompositionNode(purposeRef: "purpose://r.b", parentRef: "purpose://r"),
            PurposeCompositionNode(
                purposeRef: "purpose://r.both",
                parentRef: "purpose://r",
                composition: try declaration(#"{"kind":"anyOf","min":2,"members":["purpose://r.a","purpose://r.b"]}"#)
            ),
        ]
        let composition = try PurposeComposition.resolved(for: "purpose://r.both", in: nodes)
        XCTAssertEqual(composition, .atLeast(requiredCount: 2, children: [.leaf("purpose://r.a"), .leaf("purpose://r.b")]))
        XCTAssertEqual(nodes[1].parentRef, "purpose://r")

        XCTAssertThrowsError(try PurposeComposition.resolved(for: "purpose://r", in: nodes)) { error in
            XCTAssertEqual(error as? PurposeCompositionDeclarationError, .missingComposition("purpose://r"))
        }
        XCTAssertThrowsError(try PurposeComposition.resolved(for: "purpose://missing", in: nodes)) { error in
            XCTAssertEqual(error as? PurposeCompositionDeclarationError, .unknownPurpose("purpose://missing"))
        }
    }
}
