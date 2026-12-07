// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@testable import CellBase

/// test.dialog.threshold, test.dialog.card and test.rank.no-text-no-action in
/// PDD_perspective-i-butler-tolkning_2026-12-06.
final class SignalMatchRankerTests: XCTestCase {

    private let policy = SignalMatchPolicy(textThreshold: 0.4)

    private func match(_ ref: String, _ score: Double) -> TextSignalMatch {
        TextSignalMatch(targetRef: ref, score: score, evidence: [ref], hasActionSignal: true)
    }

    func testNoTextEvidenceGivesNoSuggestionWhateverTheContextSays() {
        let context = [ContextSignal(targetRef: "p.a", weight: 1.0, source: .fulfilledPurpose, label: "vane")]
        let decision = SignalMatchRanker.decide(textMatches: [], context: context, policy: policy)
        XCTAssertEqual(decision.outcome, .unknown)
        XCTAssertNil(decision.best)
        XCTAssertEqual(decision.options, [])
    }

    func testStrongAndClearMatchActs() {
        // strength 0.8 / 0.4 = 2.0, margin 1 - 0.2 / 0.8 = 0.75
        let decision = SignalMatchRanker.decide(textMatches: [match("p.a", 0.8), match("p.b", 0.2)], policy: policy)
        XCTAssertEqual(decision.outcome, .act)
        XCTAssertEqual(decision.best?.targetRef, "p.a")
        XCTAssertEqual(decision.strength, 2.0, accuracy: 1e-9)
        XCTAssertEqual(decision.margin, 0.75, accuracy: 1e-9)
    }

    func testStrongButCloseMatchAsks() {
        // strength 2.0 but margin 1 - 0.7 / 0.8 = 0.125 < 0.3
        let decision = SignalMatchRanker.decide(textMatches: [match("p.a", 0.8), match("p.b", 0.7)], policy: policy)
        XCTAssertEqual(decision.outcome, .ask)
        XCTAssertEqual(decision.options.map(\.targetRef), ["p.a", "p.b"])
    }

    func testWeakMatchAsksAndVeryWeakMatchIsUnknown() {
        // 0.3 / 0.4 = 0.75: under act (1.25), over ask (0.5)
        XCTAssertEqual(SignalMatchRanker.decide(textMatches: [match("p.a", 0.3)], policy: policy).outcome, .ask)
        // 0.1 / 0.4 = 0.25: under ask
        let unknown = SignalMatchRanker.decide(textMatches: [match("p.a", 0.1)], policy: policy)
        XCTAssertEqual(unknown.outcome, .unknown)
        XCTAssertEqual(unknown.options, [])
    }

    func testCardHasAtMostThreeOptionsAndSkipsThoseWithoutEnoughText() {
        let matches = [match("p.a", 0.30), match("p.b", 0.28), match("p.c", 0.26), match("p.d", 0.24), match("p.e", 0.05)]
        let decision = SignalMatchRanker.decide(textMatches: matches, policy: policy)
        XCTAssertEqual(decision.outcome, .ask)
        XCTAssertEqual(decision.options.map(\.targetRef), ["p.a", "p.b", "p.c"])
        // optionFloor 0.3 * 0.4 = 0.12: p.e can never be an option
        let two = SignalMatchRanker.decide(textMatches: [match("p.a", 0.30), match("p.e", 0.05)], policy: policy)
        XCTAssertEqual(two.options.map(\.targetRef), ["p.a"])
    }

    func testContextLiftsACandidatePastTheTextWinner() {
        // p.b: 0.25 * (1 + 3 * 0.5) = 0.625 >= 0.5
        let context = [ContextSignal(targetRef: "p.b", weight: 0.5, source: .fulfilledPurpose, label: "du pleier å gjøre dette")]
        let decision = SignalMatchRanker.decide(textMatches: [match("p.a", 0.5), match("p.b", 0.25)], context: context, policy: policy)
        XCTAssertEqual(decision.best?.targetRef, "p.b")
        XCTAssertEqual(decision.best?.contextLabels, ["du pleier å gjøre dette"])
        // required 0.4 * (1 - 0.5 * 0.5) = 0.3; strength 0.25 / 0.3 < 1.25: asks, does not act
        XCTAssertEqual(decision.outcome, .ask)
    }

    func testContextLowersTheRequirementByAtMostTheRelief() {
        // weight 1.0 halves the requirement: 0.4 -> 0.2. 0.26 / 0.2 = 1.3 >= 1.25, no runner-up.
        let context = [ContextSignal(targetRef: "p.a", weight: 1.0, source: .state, label: "du er på et arrangement")]
        XCTAssertEqual(SignalMatchRanker.decide(textMatches: [match("p.a", 0.26)], context: context, policy: policy).outcome, .act)
        XCTAssertEqual(SignalMatchRanker.decide(textMatches: [match("p.a", 0.26)], policy: policy).outcome, .ask)
    }

    func testContextForATargetWithoutTextEvidenceChangesNothing() {
        let context = [ContextSignal(targetRef: "p.z", weight: 1.0, source: .entity, label: "kjent person")]
        let with = SignalMatchRanker.decide(textMatches: [match("p.a", 0.8)], context: context, policy: policy)
        let without = SignalMatchRanker.decide(textMatches: [match("p.a", 0.8)], policy: policy)
        XCTAssertEqual(with, without)
    }

    func testStrictPolicyAsksWhereTheStandardActs() {
        // strength 0.6 / 0.4 = 1.5: acts under standard, asks under strict (2.0)
        let matches = [match("p.a", 0.6)]
        XCTAssertEqual(SignalMatchRanker.decide(textMatches: matches, policy: policy).outcome, .act)
        XCTAssertEqual(SignalMatchRanker.decide(textMatches: matches, policy: policy.strict()).outcome, .ask)
    }
}
