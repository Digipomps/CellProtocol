// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@testable import CellBase

final class InterestFieldMatcherTests: XCTestCase {

    /// The agreed word list (PDD_felles-matching_2026-12-15, test.fm.ordliste):
    /// short words, inflection, compounds, and words that only share letters.
    private static let wordList: [(interest: String, text: String, matches: Bool)] = [
        // Short words
        ("KI", "Kommunenes KI-løft: Fra prat til praksis", true),
        ("ki", "Verdensledende norske KI-byggere", true),
        ("KI", "Bemanning og kompetanse i psykisk helsevern", false),
        ("KI", "Arkitektur og byrom", false),
        ("KI", "Den norske kirkes forsoningsarbeid", false),
        ("EU", "EUs industripolitikk og norsk konkurransekraft", true),
        ("EU", "Hva skjer hvis Island blir EU-medlem?", true),
        ("EU", "Dødshjelp og eutanasidebatt", false),
        ("EU", "Badstuen som verktøy i kommunal områdeutvikling", false),
        ("AI", "Hvem har ansvaret i en AI-drevet hverdag?", true),
        ("AI", "Sam Eydes plass, mai", false),
        ("FN", "FNs sikkerhetsråd", true),
        // Inflection
        ("skole", "Skolen som arena", true),
        ("bolig", "Nye boliger i distriktene", true),
        ("sykehus", "Sykehusene i nord", true),
        ("fastlege", "Fastlegene slutter", true),
        ("kunst", "Kunstnere og kunsten å leve", true),
        ("møteplass", "Moteplasser for unge", true),
        ("hav", "Livet i havet", true),
        ("mat", "Maten vi kaster", true),
        // Compounds
        ("helse", "Folkehelsearbeidet i kommunene", true),
        ("havvind", "Havvindutbygging møter motstand", true),
        ("klima", "Klimatilpasning koster", true),
        ("skatt", "Formuesskatten splitter", true),
        ("kraft", "Vannkraft og kjernekraft", true),
        ("teknologi", "Velferdsteknologi i hjemmet", true),
        // Words that share letters and mean something else
        ("kunst", "Kunstig intelligens i helsetjenesten", false),
        ("politi", "Norsk politikk i endring", false),
        ("politi", "Geopolitisk uro", false),
        ("sport", "Kollektivtransport i byene", false),
        ("sport", "Eksport av sjømat", false),
        ("arbeid", "Samarbeid på tvers", false),
        ("eldre", "Foreldre og skole", false),
        ("kraft", "Bærekraft og konkurransekraft", false),
        ("kreft", "Sterke drivkrefter", false),
        ("hund", "Hundre dager igjen", false),
        ("fred", "Fredag på torget", false),
        ("sikkerhet", "Usikkerhet i markedet", false),
        ("hav", "Havnen i Arendal", false),
        ("rus", "Er Norge rustet?", false),
        // Several words: all must be in the same text
        ("psykisk helse", "Ungdom og psykisk helse", true),
        ("psykisk helse", "Helse i arbeidslivet", false),
        ("kunstig intelligens", "Kunstig intelligens i skolen", true),
        ("hav og kyst", "Kysten og havet", true)
    ]

    func testWordList() async throws {
        XCTAssertGreaterThanOrEqual(Self.wordList.count, 40)
        var wrong = [String]()
        for row in Self.wordList {
            let matched = try await titleMatches(row.interest, row.text)
            if matched != row.matches {
                wrong.append("«\(row.interest)» / «\(row.text)»: expected \(row.matches), got \(matched)")
            }
        }
        XCTAssertEqual(wrong, [])
    }

    func testShortGenitiveIsOffForExistingCallers() {
        XCTAssertFalse(TextSignalMatcher.termMatchesToken("eu", "eus"))
        XCTAssertTrue(TextSignalMatcher.termMatchesToken("eu", "eus", allowShortGenitive: true))
        XCTAssertFalse(TextSignalMatcher.termMatchesToken("ki", "kino", allowShortGenitive: true))
    }

    func testFieldsStrengthenEachOtherAndInterestsAreSummed() async throws {
        let index = InterestFieldMatcher.Index([
            candidate("topic", title: "Noe annet", topics: ["KI i skolen"]),
            candidate("both", title: "KI på timeplanen", topics: ["KI i skolen"]),
            candidate("two-interests", title: "KI og personvern", topics: ["KI og personvern"]),
            candidate("none", title: "Konsert", topics: [])
        ])
        let result = try await InterestFieldMatcher.match(
            interests: ["KI", "personvern"], in: index, tokenPrefix: "test.fields"
        )
        XCTAssertTrue(result.complete)
        XCTAssertEqual(result.matches.map(\.candidateID), ["two-interests", "both", "topic"])
        XCTAssertEqual(result.matches[0].score, 1.5, accuracy: 1e-9)
        XCTAssertEqual(result.matches[1].score, 0.75, accuracy: 1e-9)
        XCTAssertEqual(result.matches[2].score, 0.5, accuracy: 1e-9)
    }

    func testEvidenceNamesTheSavedInterestAndTheFieldThatGaveThePoints() async throws {
        let index = InterestFieldMatcher.Index([
            candidate("a", title: "Robotene kommer", topics: ["Arbeidsliv", "KI i skolen"]),
            candidate("b", title: "Statens KI-strategi", topics: [])
        ])
        let result = try await InterestFieldMatcher.match(
            interests: ["KI", "ki "], in: index, tokenPrefix: "test.evidence"
        )
        XCTAssertEqual(result.matches.map(\.evidence), [
            [InterestFieldEvidence(interest: "KI", fieldID: "topic", value: "KI i skolen")],
            [InterestFieldEvidence(interest: "KI", fieldID: "title", value: "Statens KI-strategi")]
        ])
    }

    func testTopicNameInsideALongerInterestMatchesOnlyForNames() async throws {
        let interest = "Jeg vil lære mer om sirkulær økonomi i praksis"
        let names = InterestFieldMatcher.Index([candidate("a", title: "", topics: ["Sirkulær økonomi"])])
        let titles = InterestFieldMatcher.Index([candidate("a", title: "Sirkulær økonomi", topics: [])])
        let byName = try await InterestFieldMatcher.match(interests: [interest], in: names, tokenPrefix: "test.name")
        let byTitle = try await InterestFieldMatcher.match(interests: [interest], in: titles, tokenPrefix: "test.title")
        XCTAssertEqual(byName.matches.map(\.candidateID), ["a"])
        XCTAssertEqual(byTitle.matches, [])
    }

    func testOrderDoesNotDependOnInputOrder() async throws {
        let candidates = (0..<60).map { number in
            candidate(
                String(format: "s%03d", number),
                title: number % 3 == 0 ? "Klima og helse" : "Klima",
                topics: number % 5 == 0 ? ["Helse i byen"] : []
            )
        }
        let interests = ["helse", "klima"]
        let expected = try await InterestFieldMatcher.match(
            interests: interests, in: .init(candidates), tokenPrefix: "test.order"
        )
        XCTAssertEqual(expected.matches.count, 60)
        for seed in 1...5 {
            let shuffled = candidates.sorted { a, b in
                (Int(a.candidateID.dropFirst())! * (seed * 7 + 1)) % 61 < (Int(b.candidateID.dropFirst())! * (seed * 7 + 1)) % 61
            }
            XCTAssertNotEqual(shuffled.map(\.candidateID), candidates.map(\.candidateID))
            let actual = try await InterestFieldMatcher.match(
                interests: interests, in: .init(shuffled), tokenPrefix: "test.order"
            )
            XCTAssertEqual(actual, expected)
        }
    }

    func testEmptyInterestsGiveNoMatches() async throws {
        let index = InterestFieldMatcher.Index([candidate("a", title: "Klima", topics: [])])
        for interests in [[], [""], ["  "], ["og"]] {
            let result = try await InterestFieldMatcher.match(
                interests: interests, in: index, tokenPrefix: "test.empty"
            )
            XCTAssertEqual(result, InterestFieldMatchResult(matches: [], complete: true))
        }
    }

    private func titleMatches(_ interest: String, _ text: String) async throws -> Bool {
        let result = try await InterestFieldMatcher.match(
            interests: [interest],
            in: .init([candidate("a", title: text, topics: [])]),
            tokenPrefix: "test.words"
        )
        return result.matches.isEmpty == false
    }

    private func candidate(_ id: String, title: String, topics: [String]) -> InterestFieldCandidate {
        InterestFieldCandidate(candidateID: id, fields: [
            InterestField(fieldID: "topic", weight: 0.5, values: topics, valuesAreNames: true),
            InterestField(fieldID: "title", weight: 0.5, values: [title])
        ])
    }
}
