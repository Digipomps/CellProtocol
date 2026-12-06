// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@testable import CellBase

/// The general text signal matcher: test.matcher.general in
/// PDD_perspective-i-butler-tolkning_2026-12-06. It runs without any scaffold,
/// capability catalogue or cell.
final class TextSignalMatcherTests: XCTestCase {

    private let terms: [TextSignalTerm] = [
        .init("purpose://democracy.vote.create", "lag", 0.45, .action),
        .init("purpose://democracy.vote.create", "avstemning", 0.6, .object),
        .init("purpose://contact.meeting.schedule", "mote", 0.5, .object),
        .init("purpose://contact.meeting.schedule", "sett opp et mote", 0.85, .phrase),
        .init("purpose://knowledge.docs.read", "dokumentasjon", 0.6, .object),
        .init("purpose://knowledge.docs.read", "les", 0.4, .action),
        .init("purpose://analysis.assessment-report", "analyse", 0.6, .action),
    ]

    func testNormalizeFoldsNorwegianLettersAndPunctuation() {
        XCTAssertEqual(TextSignalMatcher.normalize("Møte på Café?"), "mote pa cafe")
        XCTAssertEqual(TextSignalMatcher.normalize("  ÆØÅ, æøå!  "), "aeoa aeoa")
        XCTAssertEqual(TextSignalMatcher.normalize("work-item #42"), "work item 42")
    }

    func testTargetIsAnOpaqueReference() {
        let best = TextSignalMatcher.bestMatch(for: "Sett opp et møte med Maren", terms: terms)
        XCTAssertEqual(best?.targetRef, "purpose://contact.meeting.schedule")
        XCTAssertEqual(best?.hasActionSignal, true)
    }

    func testInflectionAndCompoundHitTheSameTerm() {
        XCTAssertEqual(TextSignalMatcher.matches(for: "les dokumentasjonssiden", terms: terms).first?.targetRef,
                       "purpose://knowledge.docs.read")
        XCTAssertNotNil(TextSignalMatcher.matches(for: "analyser teksten", terms: terms).first { $0.targetRef == "purpose://analysis.assessment-report" })
    }

    func testActionTermDoesNotMatchInsideACompound() {
        let hit = TextSignalMatcher.matches(for: "kundeanalyse", terms: terms).first { $0.targetRef == "purpose://analysis.assessment-report" }
        XCTAssertNil(hit)
    }

    func testNegationRemovesTheSignal() {
        let negated = TextSignalMatcher.matches(for: "ikke lag en avstemning om dette", terms: terms)
        XCTAssertNil(negated.first { $0.targetRef == "purpose://democracy.vote.create" })
        let affirmed = TextSignalMatcher.matches(for: "lag en avstemning om dette", terms: terms)
        XCTAssertEqual(affirmed.first?.targetRef, "purpose://democracy.vote.create")
    }

    func testNegationMarkerInsideAWordIsNotANegation() {
        // "avstemningen" contains "ingen"; it must not negate what follows.
        let matches = TextSignalMatcher.matches(for: "avstemningen trenger et mote", terms: terms)
        XCTAssertNotNil(matches.first { $0.targetRef == "purpose://contact.meeting.schedule" })
    }

    func testObjectOnlyMatchIsCapped() {
        let match = TextSignalMatcher.matches(for: "avstemning", terms: terms).first
        XCTAssertEqual(match?.hasActionSignal, false)
        XCTAssertLessThanOrEqual(match?.score ?? 1, 0.45)
    }

    func testEmptyLexiconOrEmptyTextGivesNothing() {
        XCTAssertEqual(TextSignalMatcher.matches(for: "lag en avstemning", terms: []), [])
        XCTAssertEqual(TextSignalMatcher.matches(for: "   ", terms: terms), [])
    }
}
