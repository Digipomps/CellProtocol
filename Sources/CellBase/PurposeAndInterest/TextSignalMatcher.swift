// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

/// Deterministic Norwegian/English text signal matching.
///
/// The general matcher for HAVEN: it turns a piece of text into ranked targets
/// with the evidence that produced each score. A target is any reference the
/// caller chooses (a purposeRef, a capability id). The matcher knows no
/// capabilities, no surfaces and no cells; Butler Chat is its first user and
/// supplies its own lexicon.
///
///  * one normalisation for every lookup,
///  * prefix matching so Norwegian inflection (analyse/analyser/analysen/
///    analysere) and compounds (dokumentasjonssiden) hit the same term,
///  * negation guards so "ikke lag en avstemning" does not score,
///  * evidence strings so every score can be explained to the owner.
///
/// It never decides that an action may run and it never grants access. It
/// ranks; `SignalMatchRanker` turns a ranking plus Perspective context into
/// act / ask / unknown, and the caller still owns the action.
public enum TextSignalMatcher {


    // MARK: - Normalisation

    /// Fold diacritics, lowercase, and reduce every non-alphanumeric run to a
    /// single space. `nb_NO` folding maps å→a, ø→o, æ→ae so "møte" and "mote"
    /// resolve to the same key.
    public static func normalize(_ text: String) -> String {
        // `.diacriticInsensitive` does not fold ø or æ - they are separate
        // letters in Unicode, not decorated vowels - so "møte" would survive as
        // "møte" and never match a folded lexicon. Map them explicitly first;
        // this is the single most load-bearing line in the matcher.
        var mapped = text.lowercased()
        for (from, to) in [("ø", "o"), ("æ", "ae"), ("å", "a"), ("ö", "o"), ("ä", "a"), ("ü", "u")] {
            mapped = mapped.replacingOccurrences(of: from, with: to)
        }
        let folded = mapped
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "nb_NO"))
            .lowercased()
        var output = ""
        output.reserveCapacity(folded.count)
        var lastWasSpace = true
        for character in folded {
            if character.isLetter || character.isNumber {
                output.append(character)
                lastWasSpace = false
            } else if lastWasSpace == false {
                output.append(" ")
                lastWasSpace = true
            }
        }
        return output.trimmingCharacters(in: .whitespaces)
    }

    /// Tokens of the normalised text, in order, without length filtering.
    /// Callers that want content words use `contentTokens`.
    public static func tokens(_ text: String) -> [String] {
        normalize(text).split(separator: " ").map(String.init)
    }

    /// Tokens that carry meaning: no stopwords, at least two characters.
    public static func contentTokens(_ text: String) -> [String] {
        tokens(text).filter { $0.count >= 2 && stopwords.contains($0) == false }
    }

    // MARK: - Term matching

    /// True when `term` matches `token` under Norwegian inflection rules.
    ///
    /// A term is stored in its shortest meaningful form ("analyse", "mot",
    /// "pamin"). Prefix matching then covers the inflected forms without a
    /// stemmer, and a contains-check covers compounds once the term is long
    /// enough that the match cannot be accidental.
    ///
    /// Terms shorter than three letters match only themselves. With
    /// `allowShortGenitive` they also match their genitive: "eu" reaches "eus".
    /// It is off by default, so existing callers are unchanged.
    public static func termMatchesToken(
        _ term: String,
        _ token: String,
        allowCompound: Bool = true,
        allowShortGenitive: Bool = false
    ) -> Bool {
        if token == term { return true }
        if allowShortGenitive, term.count == 2, token == term + "s" { return true }
        // Short terms allow only a short inflectional tail, so "ide" reaches
        // ideen/ideer/ideene but never identitet.
        let allowedTail = term.count >= 5 ? 7 : 3
        if term.count >= 3, token.hasPrefix(term), token.count <= term.count + allowedTail { return true }
        // Compound match only for nouns. A verb inflects at the end and never
        // sits inside a compound: "kundeanalyse" is a thing, not a request to
        // analyse, and treating it as one routed a surface lookup to the
        // advisory report writer.
        if allowCompound, term.count >= 5, token.contains(term) { return true }
        return false
    }

    // MARK: - Scoring

    /// Ranked target matches for `text`, best first.
    ///
    /// - Parameters:
    ///   - text: the raw user prompt.
    ///   - terms: the lexicon to score against.
    ///   - minimumScore: matches below this are dropped.
    public static func matches(
        for text: String,
        terms: [TextSignalTerm],
        minimumScore: Double = 0.12
    ) -> [TextSignalMatch] {
        let normalized = normalize(text)
        guard normalized.isEmpty == false else { return [] }
        let tokenList = normalized.split(separator: " ").map(String.init)
        guard tokenList.isEmpty == false else { return [] }

        var accumulators: [String: Accumulator] = [:]

        for term in terms {
            guard let hit = firstHit(for: term, normalized: normalized, tokens: tokenList) else { continue }
            if isNegated(at: hit.characterIndex, in: normalized) {
                accumulators[term.targetRef, default: Accumulator()].negatedHits += 1
                continue
            }
            var accumulator = accumulators[term.targetRef] ?? Accumulator()
            switch term.role {
            case .action:
                accumulator.actionWeight += term.weight
                accumulator.evidence.append(hit.surface)
            case .object:
                accumulator.objectWeight += term.weight
                accumulator.evidence.append(hit.surface)
            case .phrase:
                accumulator.phraseWeight += term.weight
                accumulator.evidence.append(hit.surface)
            case .anti:
                accumulator.antiWeight += term.weight
            }
            accumulators[term.targetRef] = accumulator
        }

        let results: [TextSignalMatch] = accumulators.compactMap { targetRef, accumulator in
            let score = accumulator.score()
            guard score >= minimumScore else { return nil }
            return TextSignalMatch(
                targetRef: targetRef,
                score: score,
                evidence: Array(orderedUnique(accumulator.evidence).prefix(4)),
                hasActionSignal: accumulator.actionWeight > 0 || accumulator.phraseWeight > 0
            )
        }

        return results.sorted {
            if abs($0.score - $1.score) > 0.001 { return $0.score > $1.score }
            return $0.targetRef < $1.targetRef
        }
    }

    /// The single best match, or nil when nothing scored.
    public static func bestMatch(for text: String, terms: [TextSignalTerm]) -> TextSignalMatch? {
        matches(for: text, terms: terms).first
    }

    // MARK: - Negation

    /// Markers that turn a hit into a non-signal when they appear shortly
    /// before it: "ikke lag en avstemning", "trenger ingen påminnelse",
    /// "bare til info: møtet er flyttet".
    public static let negationMarkers: [String] = [
        "ikke", "ikkje", "ingen", "inga", "aldri", "slutt a", "slutte a",
        "uten a", "trenger ikke", "trengs ikke", "ikke behov", "bare til info",
        "til info", "fyi", "do not", "dont", "no need", "already", "allerede"
    ]

    /// True when a negation marker occurs within `window` characters before
    /// `index` in the normalised string.
    ///
    /// The window is snapped forward to the next word boundary, and markers are
    /// matched on whole words. Without that, "avstemningen", "tingen" and
    /// "meningen" all contain "ingen", and every sentence using one of them
    /// would look like a refusal.
    public static func isNegated(at index: Int, in normalized: String, window: Int = 34) -> Bool {
        guard index > 0 else { return false }
        let characters = Array(normalized)
        var lowerBound = max(0, index - window)
        if lowerBound > 0 {
            while lowerBound < index, characters[lowerBound] != " " { lowerBound += 1 }
        }
        guard lowerBound < index else { return false }
        let prefix = String(characters[lowerBound..<index])
        return negationMarkers.contains { containsWholeMarker(prefix, $0) }
    }

    /// Whole-word containment: `marker` must sit between word boundaries in
    /// `haystack`. Both are already normalised, so a space test is enough.
    public static func containsWholeMarker(_ haystack: String, _ marker: String) -> Bool {
        guard marker.isEmpty == false else { return false }
        return " \(haystack) ".contains(" \(marker) ")
    }

    // MARK: - Shape of the prompt

    /// True when the prompt reads as a question rather than an instruction.
    public static func isQuestion(_ text: String) -> Bool {
        if text.contains("?") { return true }
        guard let first = contentTokens(text).first else { return false }
        return questionOpeners.contains(first)
    }

    /// A crude measure of how much the user actually told us: the number of
    /// distinct content tokens. One or two means we should ask rather than act.
    public static func specificity(_ text: String) -> Int {
        Set(contentTokens(text)).count
    }

    // MARK: - Internals

    private struct Accumulator {
        var actionWeight: Double = 0
        var objectWeight: Double = 0
        var phraseWeight: Double = 0
        var antiWeight: Double = 0
        var negatedHits: Int = 0
        var evidence: [String] = []

        /// Saturating sum. An object-only match (the user named a thing but no
        /// verb) is capped so it can surface as "did you mean" without ever
        /// clearing an action threshold on its own.
        func score() -> Double {
            let positive = actionWeight + objectWeight + phraseWeight
            guard positive > 0 else { return 0 }
            let net = max(0, positive - antiWeight - (Double(negatedHits) * 0.35))
            let saturated = 1 - exp(-net / 0.85)
            if actionWeight == 0 && phraseWeight == 0 {
                return min(saturated, 0.45)
            }
            return min(saturated, 0.99)
        }
    }

    /// Order-preserving de-duplication; avoids NSOrderedSet so the same code
    /// runs on Linux Foundation in CI and on macOS locally.
    private static func orderedUnique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        var output: [String] = []
        for value in values where seen.insert(value).inserted {
            output.append(value)
        }
        return output
    }

    private struct Hit {
        let surface: String
        let characterIndex: Int
    }

    private static func firstHit(for term: TextSignalTerm, normalized: String, tokens: [String]) -> Hit? {
        if term.term.contains(" ") {
            guard let range = normalized.range(of: term.term) else { return nil }
            let index = normalized.distance(from: normalized.startIndex, to: range.lowerBound)
            return Hit(surface: term.term, characterIndex: index)
        }
        var cursor = 0
        let allowCompound = term.role != .action
        for token in tokens {
            if termMatchesToken(term.term, token, allowCompound: allowCompound) {
                return Hit(surface: token, characterIndex: cursor)
            }
            cursor += token.count + 1
        }
        return nil
    }

    private static let questionOpeners: Set<String> = [
        "hva", "hvem", "hvor", "hvordan", "hvorfor", "hvilken", "hvilke", "hvilket",
        "kan", "kunne", "har", "finnes", "gar", "vet", "what", "who", "where",
        "how", "why", "which", "can", "does", "do", "is"
    ]

    private static let stopwords: Set<String> = [
        "og", "eller", "men", "at", "som", "det", "den", "de", "en", "et", "ei",
        "er", "var", "har", "hadde", "vil", "skal", "kan", "ma", "bor", "blir",
        "jeg", "du", "vi", "dere", "han", "hun", "meg", "deg", "oss", "min",
        "mitt", "mine", "din", "ditt", "var", "til", "for", "med", "pa", "i",
        "av", "om", "fra", "over", "under", "the", "and", "or", "to", "for",
        "with", "of", "in", "on", "at", "a", "an", "is", "are", "be", "please",
        "vaer", "sa", "na", "her", "der", "dette", "disse", "noe", "noen", "litt"
    ]
}

/// One weighted signal in a lexicon.
public struct TextSignalTerm: Equatable, Sendable {
    public enum Role: Equatable, Sendable {
        /// A verb or an explicit instruction: "lag", "book", "minn meg".
        case action
        /// A noun the target owns: "avstemning", "pamin", "moterom".
        case object
        /// A multi-word phrase, matched against the whole normalised string.
        case phrase
        /// A term that argues against this target.
        case anti
    }

    /// What the term points at: a purposeRef, a capability id, any stable key.
    public let targetRef: String
    public let term: String
    public let weight: Double
    public let role: Role

    public init(_ targetRef: String, _ term: String, _ weight: Double, _ role: Role) {
        self.targetRef = targetRef
        self.term = TextSignalMatcher.normalize(term)
        self.weight = weight
        self.role = role
    }
}

/// A ranked target match with the evidence that produced it.
public struct TextSignalMatch: Equatable, Sendable {
    public let targetRef: String
    public let score: Double
    public let evidence: [String]
    /// True when at least one verb or phrase matched, not only a noun.
    public let hasActionSignal: Bool

    public init(targetRef: String, score: Double, evidence: [String], hasActionSignal: Bool) {
        self.targetRef = targetRef
        self.score = score
        self.evidence = evidence
        self.hasActionSignal = hasActionSignal
    }
}
