// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
@testable import CellBase

/// The negation node, above all what it says when nobody has answered.
final class PurposeNegationTests: XCTestCase {
    private let a = "purpose://test.a", b = "purpose://test.b", sent = "purpose://test.send-before-yes"

    private func context(_ records: [(String, PurposeResolutionStatus, TimeInterval)], at: TimeInterval = 1_000) -> PurposeCompositionEvaluationContext {
        .init(evaluatedAt: at, purposeResolutions: records.map { .init(purposeRef: $0.0, status: $0.1, resolvedAt: $0.2) })
    }

    // MARK: - One purpose

    func testUnknownStaysUnknownAndIsNeverSatisfied() {
        let node = PurposeComposition.not(.leaf(sent))
        for silent in [context([]), context([(sent, .started, 10)]), context([(sent, .failed, 2_000)]), context([(a, .failed, 10)])] {
            let result = node.evaluate(in: silent)
            XCTAssertEqual(result.status, .unsatisfied)
            XCTAssertEqual(result.score, 0)
            XCTAssertEqual(result.blockingReason, PurposeComposition.missingNegationEvidence)
            XCTAssertEqual(result.missingPurposeRefs, [sent])
            XCTAssertEqual(node.verdict(in: silent), .unknown)
        }
    }

    func testEvidenceThatItDidNotHappenSatisfiesTheNegation() {
        let node = PurposeComposition.not(.leaf(sent)), known = context([(sent, .failed, 10)])
        let result = node.evaluate(in: known)
        XCTAssertEqual(result.status, .satisfied)
        XCTAssertEqual(result.completedAt, 10)
        XCTAssertEqual(result.satisfiedPurposeRefs, [], "the forbidden purpose must not be listed as fulfilled")
        XCTAssertEqual(node.verdict(in: known), .fulfilled)
    }

    func testWhatHappenedBreaksTheNegationAndCannotBeUndone() {
        let node = PurposeComposition.not(.leaf(sent))
        for broken in [context([(sent, .succeeded, 10)]), context([(sent, .succeeded, 10), (sent, .failed, 20)])] {
            let result = node.evaluate(in: broken)
            XCTAssertEqual(result.status, .unsatisfied)
            XCTAssertEqual(result.blockingReason, PurposeComposition.negatedPurposeFulfilled)
            XCTAssertEqual(node.verdict(in: broken), .refuted)
        }
    }

    func testNewAttemptReopensTheQuestion() {
        XCTAssertEqual(PurposeComposition.not(.leaf(sent)).verdict(in: context([(sent, .failed, 10), (sent, .started, 20)])), .unknown)
    }

    // MARK: - Every combination of two purposes, against a three-valued table

    func testTruthTable() {
        typealias V = PurposeCompositionVerdict
        func flip(_ v: V) -> V { v == .fulfilled ? .refuted : v == .refuted ? .fulfilled : .unknown }
        func and(_ x: V, _ y: V) -> V { x == .refuted || y == .refuted ? .refuted : x == .fulfilled && y == .fulfilled ? .fulfilled : .unknown }
        func or(_ x: V, _ y: V) -> V { flip(and(flip(x), flip(y))) }
        func records(_ ref: String, _ v: V, _ t: TimeInterval) -> [(String, PurposeResolutionStatus, TimeInterval)] {
            v == .unknown ? [] : [(ref, v == .fulfilled ? .succeeded : .failed, t)]
        }
        let A = PurposeComposition.leaf(a), B = PurposeComposition.leaf(b)
        for x in [V.fulfilled, .refuted, .unknown] {
            for y in [V.fulfilled, .refuted, .unknown] {
                let c = context(records(a, x, 1) + records(b, y, 2))
                let cases: [(PurposeComposition, V)] = [
                    (.not(A), flip(x)), (.not(.not(A)), x), (.not(.not(.not(A))), flip(x)),
                    (.allOf([A, B]), and(x, y)), (.not(.allOf([A, B])), flip(and(x, y))), (.allOf([A, .not(B)]), and(x, flip(y))),
                    (.anyOf([A, B]), or(x, y)), (.not(.anyOf([A, B])), flip(or(x, y))), (.anyOf([A, .not(B)]), or(x, flip(y))),
                    (.atLeast(requiredCount: 2, children: [A, B]), and(x, y)),
                    (.not(.atLeast(requiredCount: 2, children: [A, B])), flip(and(x, y))),
                    (.sequence([A, .not(B)]), and(x, flip(y))), (.not(.sequence([A, B])), flip(and(x, y)))
                ]
                for (node, expected) in cases {
                    XCTAssertEqual(node.verdict(in: c), expected, "\(node) a=\(x) b=\(y)")
                    XCTAssertEqual(node.evaluate(in: c).isSatisfied, expected == .fulfilled, "\(node) a=\(x) b=\(y)")
                }
            }
        }
    }

    func testImpossibleOrEmptyGroupIsNotNegatedForFree() {
        for child in [PurposeComposition.anyOf([]), .atLeast(requiredCount: 3, children: [.leaf(a)])] {
            XCTAssertEqual(PurposeComposition.not(child).verdict(in: context([(a, .failed, 1)])), .unknown)
        }
        XCTAssertEqual(PurposeComposition.not(.allOf([])).verdict(in: context([])), .refuted)
    }

    func testNegatedSequenceIsSatisfiedByTheWrongOrder() {
        let c = context([(a, .succeeded, 20), (b, .succeeded, 10)])
        XCTAssertEqual(PurposeComposition.not(.sequence([.leaf(a), .leaf(b)])).verdict(in: c), .fulfilled)
    }

    func testLeavesKnowTheirSign() {
        let node = PurposeComposition.allOf([.leaf(a), .not(.anyOf([.leaf(b), .not(.leaf(sent))]))])
        XCTAssertEqual(node.leafPurposeRefs, [a, b, sent])
        XCTAssertEqual(node.affirmedLeafPurposeRefs, [a, sent])
        XCTAssertEqual(node.negatedLeafPurposeRefs, [b])
    }

    // MARK: - Format

    func testJSONFormAndRoundTrip() throws {
        let node = PurposeComposition.allOf([.leaf(a), .not(.leaf(sent, name: "Send før ja"))])
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(node)
        XCTAssertEqual(String(data: data, encoding: .utf8), #"{"children":[{"purposeRef":"purpose://test.a","type":"purpose"},{"children":[{"name":"Send før ja","purposeRef":"purpose://test.send-before-yes","type":"purpose"}],"type":"not"}],"type":"allOf"}"#)
        XCTAssertEqual(try JSONDecoder().decode(PurposeComposition.self, from: data), node)
        for wrong in [#"{"type":"not","children":[]}"#, #"{"type":"not","children":[{"type":"purpose","purposeRef":"a"},{"type":"purpose","purposeRef":"b"}]}"#] {
            XCTAssertThrowsError(try JSONDecoder().decode(PurposeComposition.self, from: Data(wrong.utf8)))
        }
    }

    func testRegisterDeclaration() throws {
        let nodes = [
            PurposeCompositionNode(purposeRef: "purpose://r", composition: .init(kind: "allOf")),
            PurposeCompositionNode(purposeRef: "purpose://r.a", parentRef: "purpose://r"),
            PurposeCompositionNode(purposeRef: "purpose://r.no", parentRef: "purpose://r", composition: .init(kind: "not", members: ["purpose://x"])),
            PurposeCompositionNode(purposeRef: "purpose://x")
        ]
        XCTAssertEqual(try PurposeComposition.resolved(for: "purpose://r", in: nodes), .allOf([.leaf("purpose://r.a"), .not(.leaf("purpose://x"))]))
        XCTAssertThrowsError(try PurposeComposition(declaration: .init(kind: "not"), members: ["x", "y"])) {
            XCTAssertEqual($0 as? PurposeCompositionDeclarationError, .notRequiresOneMember(2))
        }
    }

    // MARK: - Reward

    func testAbsenceAloneIsNeverRewardedAndABreachCostsTheRound() {
        func derived(_ c: PurposeComposition, _ r: [(String, PurposeResolutionStatus, TimeInterval)]) -> [TimeInterval] {
            ComposedPurposeFulfilment.fulfilments(of: [.init(purposeRef: "purpose://whole", composition: c)], from: context(r).purposeResolutions).map(\.resolvedAt)
        }
        XCTAssertEqual(derived(.not(.leaf(b)), [(b, .failed, 1), (b, .failed, 2)]), [])
        let node = PurposeComposition.allOf([.leaf(a), .not(.leaf(b))])
        XCTAssertEqual(derived(node, [(a, .succeeded, 1)]), [], "no evidence about b")
        XCTAssertEqual(derived(node, [(a, .succeeded, 1), (b, .failed, 2)]), [2])
        XCTAssertEqual(derived(node, [(a, .succeeded, 1), (b, .succeeded, 2), (b, .failed, 3)]), [], "b happened")
        XCTAssertEqual(derived(node, [(a, .succeeded, 1), (b, .succeeded, 2), (a, .succeeded, 4), (b, .failed, 5)]), [5], "a new round")
    }

    // MARK: - «Ikke bruk når» in the goal engine and Perspective

    private func goal(_ predicate: GoalPredicate, _ observations: [GoalObservation], sources: [String] = ["s"]) -> GoalEvaluation {
        GoalEvaluationEngine.evaluate(definition: definition(predicate, sources: sources), observations: observations, evaluatedAt: "2027-01-01T20:00:00Z")
    }
    private func definition(_ predicate: GoalPredicate, sources: [String] = ["s"]) -> GoalDefinition {
        GoalDefinition(goalID: "g", purposeRef: "purpose://g", title: "t", description: "d", lifecycle: .continuous,
                       evaluatorKind: .statePredicate, evidenceSources: sources.map { GoalEvidenceSource(sourceID: $0) }, predicate: predicate)
    }

    func testNegatedPredicateNeedsAFreshAnswer() {
        let analysis = GoalPredicate(kind: "contains-label", sourceID: "s", expected: "ren-analyse")
        XCTAssertEqual(goal(.not(analysis), [.init(sourceID: "s", labels: ["bygg"])]).status, .satisfied)
        XCTAssertEqual(goal(.not(analysis), [.init(sourceID: "s", labels: ["ren-analyse"])]).status, .active)
        XCTAssertEqual(goal(.not(analysis), []).status, .unknown)
        XCTAssertEqual(goal(.not(analysis), [.init(sourceID: "s", status: .stale, labels: [])]).status, .unknown)
        XCTAssertEqual(goal(.not(analysis), [.init(sourceID: "s", status: .missing, labels: [])]).status, .unknown)
        XCTAssertEqual(goal(.not(analysis), [.init(sourceID: "s", status: .denied)]).status, .blocked)
        XCTAssertEqual(goal(.not(.not(analysis)), [.init(sourceID: "s", labels: ["ren-analyse"])]).status, .satisfied)
    }

    func testNegationOfWhatCannotBeReadIsUnknown() {
        let observed = [GoalObservation(sourceID: "s", labels: ["x"])]
        for broken in [GoalPredicate(kind: "ukjent"), GoalPredicate(kind: "contains-label", sourceID: "feil", expected: "x"),
                       GoalPredicate(kind: "contains-label", sourceID: "s"), GoalPredicate(kind: "value", sourceID: "s", operation: "==", expected: "x"),
                       GoalPredicate(kind: "all"), GoalPredicate(kind: "any"), GoalPredicate(kind: "not")] {
            XCTAssertEqual(goal(.not(broken), observed).status, .unknown, "\(broken)")
            XCTAssertNotEqual(goal(broken, observed).status, .satisfied)
        }
    }

    func testPerspectiveKeepsAPurposeOffUntilItKnowsTheExceptionDoesNotApply() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000), skill = "purpose://skill.pdd"
        let predicate = GoalPredicate(kind: "all", all: [
            GoalPredicate(kind: "contains-label", sourceID: "s", expected: "utvikling"),
            .not(GoalPredicate(kind: "contains-label", sourceID: "s", expected: "ren-analyse"))])
        var state = PerspectiveContextState(configuration: .init(
            sources: [.init(sourceID: "s", endpoint: "cell:///s")],
            rules: [.init(id: "r", definition: definition(predicate), label: "bruk", purposeWeights: [skill: 1])]))
        func observe(_ revision: Int, _ labels: [String]) throws {
            try state.ingest(.init(revision: revision, observedAt: now, validUntil: now.addingTimeInterval(60), transition: "entered", labels: labels), sourceID: "s", eventID: "e\(revision)", snapshot: false, now: now)
        }
        XCTAssertNil(state.decision(now: now).purposeWeights[skill], "no answer yet")
        try observe(1, ["utvikling"]); XCTAssertEqual(state.decision(now: now).purposeWeights[skill], 1)
        try observe(2, ["utvikling", "ren-analyse"]); XCTAssertNil(state.decision(now: now).purposeWeights[skill])
        try observe(3, ["utvikling"]); XCTAssertEqual(state.decision(now: now).purposeWeights[skill], 1)
        XCTAssertNil(state.decision(now: now.addingTimeInterval(61)).purposeWeights[skill], "the answer has expired")
    }
}
