// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@testable import CellBase

final class WordSenseResolverTests: XCTestCase {
    private let day: TimeInterval = 24 * 3600
    private let key = AmbiguousWord(
        id: "key", forms: ["nøkkel", "nøkkelen", "nøkler", "nøklene"], frames: ["gi", "hent"],
        senses: [
            WordSense(ref: "errand", label: "En nøkkel jeg skal levere", cues: [.init("møte", 0.6), .init("fredag", 0.6), .init("dør", 0.9)]),
            WordSense(ref: "secret", label: "En kode eller et passord", isGuarded: true, cues: [.init("api", 1.2), .init("server", 0.9)])
        ])

    private func read(_ text: String, conversation: [String] = [], context: [ContextSignal] = [],
                      learned: [FulfilledPurposeWeight] = [], now: TimeInterval = 0) -> WordSenseReading? {
        WordSenseResolver.readings(in: text, words: [key], conversation: conversation, context: context, learned: learned, now: now).first
    }

    private func answers(_ count: Int, _ sense: String = "errand", frame: String = "gi") -> [FulfilledPurposeWeight] {
        let ref = WordSenseResolver.learningRef(wordID: "key", frame: frame, senseRef: sense)
        var state: FulfilledPurposeWeight?
        for n in 0..<count {
            state = FulfilledPurposeWeighting.apply(.fulfilled, observationID: "\(n)", to: state, purposeRef: ref, now: 0,
                                                    policy: WordSenseResolver.learningPolicy)
        }
        return state.map { [$0] } ?? []
    }

    func testTheWordAloneGivesBothMeaningsAndAQuestion() {
        let reading = read("Gi henne nøkkelen")
        XCTAssertEqual(reading?.outcome, .ask)
        XCTAssertNil(reading?.sense)
        XCTAssertEqual(reading?.options.map(\.ref), ["errand", "secret"])
        XCTAssertEqual(reading?.frame, "gi")
    }

    func testAShortCueTakesOnlyARealEnding() {
        let word = AmbiguousWord(id: "key", forms: ["nøkkelen"], senses: [
            WordSense(ref: "errand", label: "", cues: [.init("lån", 0.9)]),
            WordSense(ref: "secret", label: "", cues: [.init("lege", 0.9)])])
        func sense(_ text: String) -> String? { WordSenseResolver.readings(in: text, words: [word], now: 0).first?.sense?.ref }
        XCTAssertNil(sense("Nøkkelen er for lang til feltet"))
        XCTAssertEqual(sense("Kan jeg låne nøkkelen"), "errand")
        XCTAssertEqual(sense("Øyelegen har nøkkelen"), "secret", "the last part of a compound")
    }

    func testTheRestOfTheMessageDecides() {
        XCTAssertEqual(read("Jeg skal møte Kari på fredag og gi henne nøkkelen")?.sense?.ref, "errand")
        XCTAssertEqual(read("Gi henne nøkkelen til API-et")?.sense?.ref, "secret")
    }

    func testACompoundEndsWithTheWord() {
        XCTAssertEqual(read("Gi henne husnøkkelen")?.surface, "husnokkelen")
        XCTAssertNil(read("Gi henne nøkkeltallene"))
        XCTAssertNil(read("Gi henne boka"))
    }

    func testCuesForBothMeaningsAreAskedAbout() {
        XCTAssertEqual(read("Møte Kari og gi henne nøkkelen til serveren")?.outcome, .ask)
        XCTAssertEqual(read("Gi henne nøkkelen til døra ved serveren på fredag, vi har møte")?.outcome, .ask)
    }

    func testPerspectiveRanksButDoesNotBringInAWord() {
        let context = [ContextSignal(targetRef: "errand", weight: 1, source: .activePurpose, label: "flytting")]
        XCTAssertEqual(read("Gi henne nøkkelen på fredag")?.outcome, .ask, "one weak cue beside a secret")
        XCTAssertEqual(read("Gi henne nøkkelen", context: context)?.outcome, .ask, "context alone is not enough beside a secret")
        var harmless = key
        harmless.senses[1].isGuarded = false
        XCTAssertEqual(WordSenseResolver.readings(in: "Gi henne nøkkelen", words: [harmless], context: context, now: 0).first?.sense?.ref, "errand")
        XCTAssertNil(read("Gi henne boka", context: context))
    }

    func testEarlierMessagesAloneOnlyChangeTheOrder() {
        let reading = read("Gi henne nøkkelen", conversation: ["Kan du sjekke API-et på serveren?"])
        XCTAssertEqual(reading?.outcome, .ask)
        XCTAssertEqual(reading?.options.first?.ref, "secret")
    }

    func testTwoEqualAnswersEndTheQuestionAndOneDoesNot() {
        XCTAssertEqual(read("Gi ham nøkkelen", learned: answers(1))?.outcome, .ask)
        let learned = read("Gi ham nøkkelen", learned: answers(2))
        XCTAssertEqual(learned?.sense?.ref, "errand")
        XCTAssertEqual(learned?.isLearned, true)
        XCTAssertEqual(read("Møte Kari fredag og gi henne nøkkelen", learned: answers(2))?.isLearned, false, "the text decided")
    }

    func testAnAnswerHoldsForItsOwnFrameOnly() {
        XCTAssertEqual(read("Hent nøkkelen", learned: answers(2))?.outcome, .ask)
    }

    func testAnAnswerFadesAndACorrectionForgetsIt() {
        XCTAssertEqual(read("Gi ham nøkkelen", learned: answers(2), now: 60 * day)?.outcome, .act)
        XCTAssertEqual(read("Gi ham nøkkelen", learned: answers(2), now: 400 * day)?.outcome, .ask)
        let ref = WordSenseResolver.learningRef(wordID: "key", frame: "gi", senseRef: "errand")
        XCTAssertNil(FulfilledPurposeWeighting.apply(.corrected, to: answers(2)[0], purposeRef: ref, now: 0,
                                                     policy: WordSenseResolver.learningPolicy))
    }

    func testNoHabitArguesAgainstASignOfASecret() {
        let context = [ContextSignal(targetRef: "errand", weight: 1, source: .activePurpose, label: "flytting")]
        for text in ["Gi henne nøkkelen til API-et", "Gi henne nøkkelen. Den er til serveren"] {
            XCTAssertNotEqual(read(text, context: context, learned: answers(10))?.sense?.ref, "errand", text)
        }
        XCTAssertNotEqual(read("Gi henne nøkkelen", conversation: ["Sett opp API-et"], learned: answers(10))?.sense?.ref, "errand")
    }

    func testWhatIsLearnedHoldsNoNameAndNoMessage() {
        XCTAssertEqual(read("Gi Kari nøkkelen")?.learningRef(for: "errand"), "key|gi|errand")
    }

    func testTheWordsSurviveAsData() throws {
        XCTAssertEqual(try JSONDecoder().decode(AmbiguousWord.self, from: JSONEncoder().encode(key)), key)
    }
}
