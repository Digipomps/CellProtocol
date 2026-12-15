// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

/// One described part of a candidate: its title, its topics, its keywords.
public struct InterestField: Sendable, Equatable {
    public var fieldID: String
    /// How much a hit in this field says, from 0 to 1.
    public var weight: Double
    /// Separate values, such as one entry per topic. All words of an interest
    /// must be found in the same value.
    public var values: [String]
    /// True for controlled names, such as topics. A value then also matches when
    /// the interest contains the whole name.
    public var valuesAreNames: Bool

    public init(fieldID: String, weight: Double, values: [String], valuesAreNames: Bool = false) {
        self.fieldID = fieldID
        self.weight = min(max(weight, 0), 1)
        self.values = values
        self.valuesAreNames = valuesAreNames
    }
}

public struct InterestFieldCandidate: Sendable, Equatable {
    /// Must be unique within one index. The first candidate with an id is kept.
    public var candidateID: String
    public var fields: [InterestField]

    public init(candidateID: String, fields: [InterestField]) {
        self.candidateID = candidateID
        self.fields = fields
    }
}

/// Which of the person's own interests matched, and where.
public struct InterestFieldEvidence: Sendable, Equatable {
    /// The interest exactly as the person saved it.
    public var interest: String
    public var fieldID: String
    /// The field value that contained the interest.
    public var value: String

    public init(interest: String, fieldID: String, value: String) {
        self.interest = interest
        self.fieldID = fieldID
        self.value = value
    }
}

public struct InterestFieldMatch: Sendable, Equatable {
    public var candidateID: String
    public var score: Double
    /// In the order the interests were given, then in the candidate's field order.
    public var evidence: [InterestFieldEvidence]

    public init(candidateID: String, score: Double, evidence: [InterestFieldEvidence]) {
        self.candidateID = candidateID
        self.score = score
        self.evidence = evidence
    }
}

public struct InterestFieldMatchResult: Sendable, Equatable {
    /// Only candidates that matched, best first, with the id as tie-break.
    public var matches: [InterestFieldMatch]
    /// False when the search ran out of time. The matches may then be partial.
    public var complete: Bool

    public init(matches: [InterestFieldMatch], complete: Bool) {
        self.matches = matches
        self.complete = complete
    }
}

/// Matches a person's saved interests against candidates described by text
/// fields, and ranks them with ``InterestPurposeWeightedSum``.
///
/// Within one interest, hits in several fields strengthen each other without
/// ever exceeding 1: `1 - (1 - w1)(1 - w2)…`. Interests are then summed, so a
/// candidate that meets two interests outranks one that meets a single one
/// equally well.
///
/// A match never grants access. The caller passes only candidates the person
/// may already see.
public enum InterestFieldMatcher {

    /// Words that contain an interest but mean something else. The key is the
    /// normalised interest word; a token containing one of the values is not a
    /// hit for it. Found in the 2026 Arendalsuka programme, where "kunst"
    /// (art) reached every meeting about "kunstig intelligens".
    public static let norwegianFalseFriends: [String: [String]] = [
        "arbeid": ["samarbeid", "medarbeid"],
        "bil": ["billig", "bild"],
        "dyr": ["dyre", "dyrt", "dyrk"],
        "eldre": ["foreldre"],
        "fly": ["flyt"],
        "fred": ["fredag", "fredrik"],
        "hav": ["havn", "havre"],
        "hund": ["hundre"],
        "klima": ["ytringsklima", "arbeidsklima"],
        "kraft": [
            "baerekraft", "konkurransekraft", "motstandskraft", "arbeidskraft",
            "drivkraft", "kraftig"
        ],
        "kreft": ["krefter", "baerekreft"],
        "kunst": ["kunstig"],
        "mat": ["matt", "match"],
        "natur": ["naturligvis", "signatur"],
        "politi": ["politik", "politisk"],
        "rus": ["rust", "russ"],
        "sikkerhet": ["usikkerhet"],
        "sport": ["transport", "eksport"],
        "tro": ["tross", "trolig", "trond", "tromso"],
        "ung": ["ungarn"]
    ]

    /// Candidates with their text split into words once. Build it when the
    /// candidates change and reuse it for every person.
    public struct Index: Sendable {
        struct Value: Sendable {
            let text: String
            let normalized: String
            let tokenIDs: Set<Int>
        }
        struct Field: Sendable {
            let fieldID: String
            let weight: Double
            let valuesAreNames: Bool
            let values: [Value]
        }
        struct Candidate: Sendable {
            let candidateID: String
            let fields: [Field]
        }

        let vocabulary: [String]
        let candidates: [Candidate]

        public init(_ input: [InterestFieldCandidate]) {
            var idsByToken = [String: Int]()
            var vocabulary = [String]()
            var seen = Set<String>()
            var prepared = [Candidate]()
            prepared.reserveCapacity(input.count)

            for candidate in input where seen.insert(candidate.candidateID).inserted {
                let fields = candidate.fields.map { field in
                    Field(
                        fieldID: field.fieldID,
                        weight: field.weight,
                        valuesAreNames: field.valuesAreNames,
                        values: field.values.map { text in
                            let normalized = TextSignalMatcher.normalize(text)
                            var tokenIDs = Set<Int>()
                            for token in normalized.split(separator: " ").map(String.init) {
                                if let id = idsByToken[token] {
                                    tokenIDs.insert(id)
                                } else {
                                    idsByToken[token] = vocabulary.count
                                    tokenIDs.insert(vocabulary.count)
                                    vocabulary.append(token)
                                }
                            }
                            return Value(text: text, normalized: normalized, tokenIDs: tokenIDs)
                        }
                    )
                }
                prepared.append(Candidate(candidateID: candidate.candidateID, fields: fields))
            }
            self.vocabulary = vocabulary
            self.candidates = prepared
        }
    }

    /// True when one word of an interest matches one word of a text. Both must
    /// be normalised.
    public static func wordMatches(
        _ word: String,
        _ token: String,
        falseFriends: [String: [String]] = norwegianFalseFriends
    ) -> Bool {
        guard TextSignalMatcher.termMatchesToken(word, token, allowShortGenitive: true) else { return false }
        if token == word { return true }
        return falseFriends[word]?.contains(where: { token.contains($0) }) != true
    }

    public static func match(
        interests: [String],
        in index: Index,
        tokenPrefix: String,
        falseFriends: [String: [String]] = norwegianFalseFriends,
        ttl: TimeInterval = 5.0
    ) async throws -> InterestFieldMatchResult {
        // "KI" and "ki" are one interest. The first spelling is the one shown.
        var queries = [(key: String, interest: String, tokenIDsByWord: [Set<Int>])]()
        var seen = Set<String>()
        for interest in interests {
            let key = TextSignalMatcher.normalize(interest)
            guard key.isEmpty == false, seen.insert(key).inserted else { continue }
            let words = Set(TextSignalMatcher.contentTokens(interest)).sorted()
            let tokenIDsByWord = words.map { word in
                Set(index.vocabulary.indices.filter {
                    wordMatches(word, index.vocabulary[$0], falseFriends: falseFriends)
                })
            }
            queries.append((key, interest, tokenIDsByWord))
        }
        guard queries.isEmpty == false else {
            return InterestFieldMatchResult(matches: [], complete: true)
        }

        var weighted = [InterestPurposeCandidate]()
        var evidenceByCandidateID = [String: [InterestFieldEvidence]]()
        for candidate in index.candidates {
            var interestWeights = [String: Double]()
            var evidence = [InterestFieldEvidence]()
            for query in queries {
                var remainder = 1.0
                for field in candidate.fields where field.weight > 0 {
                    guard let hit = field.values.first(where: { value in
                        contains(query.tokenIDsByWord, in: value)
                            || (field.valuesAreNames && names(value, in: query.key))
                    }) else { continue }
                    remainder *= 1 - field.weight
                    evidence.append(
                        InterestFieldEvidence(interest: query.interest, fieldID: field.fieldID, value: hit.text)
                    )
                }
                if remainder < 1 { interestWeights[query.key] = 1 - remainder }
            }
            guard interestWeights.isEmpty == false else { continue }
            weighted.append(
                InterestPurposeCandidate(matchPurposeID: candidate.candidateID, interestWeights: interestWeights)
            )
            evidenceByCandidateID[candidate.candidateID] = evidence
        }
        guard weighted.isEmpty == false else {
            return InterestFieldMatchResult(matches: [], complete: true)
        }

        let result = try await InterestPurposeWeightedSum.match(
            requesterInterestWeights: Dictionary(uniqueKeysWithValues: queries.map { ($0.key, 1.0) }),
            candidates: weighted,
            tokenPrefix: tokenPrefix,
            ttl: ttl
        )
        return InterestFieldMatchResult(
            matches: result.matches.filter { $0.score > 0 }.map {
                InterestFieldMatch(
                    candidateID: $0.matchPurposeID,
                    score: $0.score,
                    evidence: evidenceByCandidateID[$0.matchPurposeID] ?? []
                )
            },
            complete: result.complete
        )
    }

    private static func contains(_ tokenIDsByWord: [Set<Int>], in value: Index.Value) -> Bool {
        tokenIDsByWord.isEmpty == false
            && tokenIDsByWord.allSatisfy { $0.isDisjoint(with: value.tokenIDs) == false }
    }

    private static func names(_ value: Index.Value, in interest: String) -> Bool {
        value.normalized.isEmpty == false
            && TextSignalMatcher.containsWholeMarker(interest, value.normalized)
    }
}
