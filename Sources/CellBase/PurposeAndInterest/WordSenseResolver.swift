// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

/// A word that can mean more than one thing, with what speaks for each meaning.
/// Pure data: a caller adds a word without adding code.
public struct AmbiguousWord: Equatable, Sendable, Codable {
    /// Stable key, part of what is learned. Not shown to anyone.
    public var id: String
    /// Every inflected form. A form also matches as the last part of a compound
    /// ("husnøkkel"), never as the first ("nøkkeltall"), when `matchesCompounds`.
    public var forms: [String]
    public var matchesCompounds: Bool
    /// Verbs that make up the frame around the word: "gi", "hent". The closest
    /// one before the word counts. What is learned holds for that frame only.
    public var frames: [String]
    public var senses: [WordSense]

    public init(id: String, forms: [String], matchesCompounds: Bool = true, frames: [String] = [], senses: [WordSense]) {
        self.id = id
        self.forms = forms.map(TextSignalMatcher.normalize)
        self.matchesCompounds = matchesCompounds
        self.frames = frames.map(TextSignalMatcher.normalize)
        self.senses = senses
    }
}

/// One meaning of an ambiguous word.
public struct WordSense: Equatable, Sendable, Codable {
    public struct Cue: Equatable, Sendable, Codable {
        public var term: String
        public var weight: Double

        public init(_ term: String, _ weight: Double) {
            self.term = TextSignalMatcher.normalize(term)
            self.weight = max(0, weight)
        }
    }

    public var ref: String
    /// Owner-readable, for the question.
    public var label: String
    /// Taking this meaning for a harmless one does harm (a password, a code).
    /// The text must be twice as clear before another meaning is taken without
    /// asking. As soon as the text speaks for this one, neither habit nor
    /// context may argue for another.
    public var isGuarded: Bool
    public var cues: [Cue]

    public init(ref: String, label: String, isGuarded: Bool = false, cues: [Cue]) {
        self.ref = ref
        self.label = label
        self.isGuarded = isGuarded
        self.cues = cues
    }
}

/// What one ambiguous word in a text was taken to mean, or what to ask.
public struct WordSenseReading: Equatable, Sendable {
    public let wordID: String
    /// The word as the text has it, normalised.
    public let surface: String
    /// The verb before it, or empty.
    public let frame: String
    /// `.act`: `sense` holds. `.ask`: put `options` to the owner. Never `.unknown`:
    /// the word is there, so there is always something to ask about.
    public let outcome: SignalMatchOutcome
    public let sense: WordSense?
    public let options: [WordSense]
    /// The words, or the labels of the context, that decided it.
    public let evidence: [String]
    /// True when the owner's earlier answers decided it.
    public let isLearned: Bool

    /// The key an answer is learned under. It holds the word, the verb and the
    /// meaning, never the message or a name.
    public func learningRef(for senseRef: String) -> String {
        WordSenseResolver.learningRef(wordID: wordID, frame: frame, senseRef: senseRef)
    }
}

/// Finds words that can mean several things and decides what they mean here.
///
/// The evidence is the other words in the text. Earlier messages, Perspective
/// and the owner's earlier answers are context: they rank the meanings of a
/// word that is in the text, and never bring in a word that is not.
/// `SignalMatchRanker` makes the decision.
public enum WordSenseResolver {
    /// Every meaning starts with the same evidence: the word itself.
    static let wordWeight = 0.35
    /// A cue in another sentence of the same text.
    static let otherSentenceShare = 0.5
    /// The most earlier messages may count for.
    static let conversationCeiling = 0.5
    /// This many equal answers before the owner is no longer asked.
    public static let answersBeforeActing = 2

    public static let policy = SignalMatchPolicy(textThreshold: 0.4)

    /// An answer holds far longer than a habit, and a correction forgets it.
    public static let learningPolicy = FulfilledPurposeWeightPolicy(
        initialWeight: 0.5, increment: 0.5, halfLifeSeconds: 365 * 24 * 3600, correctionRetention: 0)

    public static func learningRef(wordID: String, frame: String, senseRef: String) -> String {
        "\(wordID)|\(frame)|\(senseRef)"
    }

    /// One reading per ambiguous word, in the order of `words`.
    ///
    /// - Parameters:
    ///   - conversation: the owner's own earlier messages, newest last.
    ///   - context: signals from Perspective, aimed at a `WordSense.ref`.
    ///   - learned: weights kept under `WordSenseReading.learningRef`.
    public static func readings(
        in text: String,
        words: [AmbiguousWord],
        conversation: [String] = [],
        context: [ContextSignal] = [],
        learned: [FulfilledPurposeWeight] = [],
        now: TimeInterval,
        policy: SignalMatchPolicy = WordSenseResolver.policy
    ) -> [WordSenseReading] {
        let sentences = text.split(whereSeparator: { ".!?\n;".contains($0) }).map { TextSignalMatcher.tokens(String($0)) }
        let earlier = conversation.map(TextSignalMatcher.tokens)
        return words.compactMap { word in
            for (sentenceIndex, tokens) in sentences.enumerated() {
                guard let index = tokens.firstIndex(where: { isForm($0, of: word) }) else { continue }
                return reading(of: word, at: index, in: sentences, sentence: sentenceIndex, conversation: earlier,
                               context: context, learned: learned, now: now, policy: policy)
            }
            return nil
        }
    }

    private static func reading(
        of word: AmbiguousWord, at index: Int, in sentences: [[String]], sentence: Int, conversation: [[String]],
        context: [ContextSignal], learned: [FulfilledPurposeWeight], now: TimeInterval, policy: SignalMatchPolicy
    ) -> WordSenseReading {
        let tokens = sentences[sentence]
        let frame = tokens[..<index].reversed().lazy.compactMap { token in
            word.frames.first { inflects($0, to: token) }
        }.first ?? ""

        var guardedCue = false
        let matches: [TextSignalMatch] = word.senses.map { sense in
            var weight = wordWeight, evidence: [String] = []
            for cue in sense.cues {
                guard let share = sentences.indices.compactMap({ i -> Double? in
                    hit(cue, in: sentences[i]) ? (i == sentence ? 1 : otherSentenceShare) : nil
                }).max() else { continue }
                weight += cue.weight * share
                evidence.append(cue.term)
            }
            if sense.isGuarded, !evidence.isEmpty { guardedCue = true }
            return TextSignalMatch(targetRef: sense.ref, score: min(0.99, 1 - exp(-weight / 0.85)),
                                   evidence: evidence, hasActionSignal: false)
        }

        var signals = context.filter { signal in word.senses.contains { $0.ref == signal.targetRef } }
        for sense in word.senses {
            let spoken = sense.cues.filter { cue in conversation.contains { hit(cue, in: $0) } }
            let weight = min(conversationCeiling, spoken.map(\.weight).reduce(0, +) * otherSentenceShare)
            if weight > 0 {
                signals.append(ContextSignal(targetRef: sense.ref, weight: weight, source: .state, label: spoken[0].term))
                // A code was just talked about: that is as good a reason to be careful.
                if sense.isGuarded { guardedCue = true }
            }
        }
        var learnedRefs = Set<String>()
        for sense in word.senses {
            let key = learningRef(wordID: word.id, frame: frame, senseRef: sense.ref)
            guard let state = learned.first(where: { $0.purposeRef == key }), state.fulfilments >= answersBeforeActing else { continue }
            let weight = FulfilledPurposeWeighting.currentWeight(of: state, now: now, policy: learningPolicy)
            guard weight > 0 else { continue }
            learnedRefs.insert(sense.ref)
            signals.append(ContextSignal(targetRef: sense.ref, weight: weight, source: .fulfilledPurpose, label: ""))
        }

        let guarded = Set(word.senses.filter(\.isGuarded).map(\.ref))
        if guardedCue {
            signals.removeAll { !guarded.contains($0.targetRef) }
            learnedRefs.formIntersection(guarded)
        }

        var decision = SignalMatchRanker.decide(textMatches: matches, context: signals, policy: policy)
        // Beside a guarded meaning the text must be twice as clear, and Perspective
        // alone is not enough. Only the owner's own answers settle it without that.
        if !guarded.isEmpty, decision.outcome == .act, let best = decision.best, !guarded.contains(best.targetRef),
           !learnedRefs.contains(best.targetRef) {
            decision = SignalMatchRanker.decide(textMatches: matches, context: signals, policy: policy.strict())
        }
        let best = decision.best
        let sense = decision.outcome == .act ? word.senses.first { $0.ref == best?.targetRef } : nil
        // The two meanings that are left are both on the card, however weak.
        let order = matches.map { match in
            (match.targetRef, match.score * (1 + policy.contextBoost * (signals.filter { $0.targetRef == match.targetRef }.map(\.weight).max() ?? 0)))
        }
        let options = word.senses.enumerated().sorted { lhs, rhs in
            let l = order[lhs.offset].1, r = order[rhs.offset].1
            return abs(l - r) > 0.001 ? l > r : lhs.offset < rhs.offset
        }.map(\.element)
        return WordSenseReading(
            wordID: word.id, surface: tokens[index], frame: frame,
            outcome: sense == nil ? .ask : .act, sense: sense,
            options: sense == nil ? Array(options.prefix(policy.maxOptions)) : [],
            evidence: (best?.evidence ?? []) + (best?.contextLabels ?? []),
            isLearned: sense.map { learnedRefs.contains($0.ref) && (best?.evidence.isEmpty ?? true) } ?? false)
    }

    private static func isForm(_ token: String, of word: AmbiguousWord) -> Bool {
        word.forms.contains { token == $0 || (word.matchesCompounds && $0.count >= 4 && token.hasSuffix($0)) }
    }

    private static func hit(_ cue: WordSense.Cue, in tokens: [String]) -> Bool {
        if cue.term.contains(" ") { return TextSignalMatcher.containsWholeMarker(tokens.joined(separator: " "), cue.term) }
        return tokens.contains { token in
            if inflects(cue.term, to: token) { return true }
            // The last part of a compound: "øyelegen" is a doctor.
            guard cue.term.count >= 4, token.count >= cue.term.count + 3 else { return false }
            return token.indices.dropFirst(3).contains { inflects(cue.term, to: String(token[$0...])) }
        }
    }

    /// Short words take a real ending only. Folding makes "lån" and "lang" alike,
    /// and a wrong cue here decides what a word means.
    private static func inflects(_ term: String, to token: String) -> Bool {
        if term.count >= 5 { return TextSignalMatcher.termMatchesToken(term, token, allowCompound: false) }
        return token.hasPrefix(term) && endings.contains(String(token.dropFirst(term.count)))
    }

    private static let endings: Set<String> = ["", "a", "e", "en", "ene", "er", "ere", "et", "n", "ne", "r", "s", "t", "te"]
}
