// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

public struct PurposeCompositionLeaf: Codable, Equatable {
    public var purposeRef: String
    public var name: String?

    public init(purposeRef: String, name: String? = nil) {
        self.purposeRef = purposeRef
        self.name = name
    }

    public init(_ purpose: Purpose) {
        self.init(purposeRef: purpose.reference, name: purpose.name)
    }
}

public enum PurposeCompositionStatus: String, Codable, Equatable, Sendable {
    case satisfied
    case partial
    case unsatisfied
}

/// Fulfilled, shown not to be fulfilled, or not known.
public enum PurposeCompositionVerdict: String, Codable, Equatable, Sendable {
    case fulfilled
    case refuted
    case unknown
}

public struct PurposeCompositionEvaluationContext: Codable, Equatable {
    public var evaluatedAt: TimeInterval
    public var purposeResolutions: [PurposeResolutionRecord]

    public init(
        evaluatedAt: TimeInterval = Date().timeIntervalSince1970,
        purposeResolutions: [PurposeResolutionRecord] = []
    ) {
        self.evaluatedAt = evaluatedAt
        self.purposeResolutions = purposeResolutions
    }

    public func latestResolution(
        for purposeRef: String,
        status: PurposeResolutionStatus = .succeeded
    ) -> PurposeResolutionRecord? {
        purposeResolutions
            .filter { record in
                record.purposeRef == purposeRef &&
                    record.status == status &&
                    record.resolvedAt <= evaluatedAt
            }
            .max { lhs, rhs in
                lhs.resolvedAt < rhs.resolvedAt
            }
    }
}

public struct PurposeCompositionEvaluation: Codable, Equatable {
    public var composition: PurposeComposition
    public var status: PurposeCompositionStatus
    public var score: Double
    public var satisfiedPurposeRefs: [String]
    public var missingPurposeRefs: [String]
    public var completedAt: TimeInterval?
    public var childResults: [PurposeCompositionEvaluation]
    public var blockingIndex: Int?
    public var blockingReason: String?

    public init(
        composition: PurposeComposition,
        status: PurposeCompositionStatus,
        score: Double,
        satisfiedPurposeRefs: [String],
        missingPurposeRefs: [String],
        completedAt: TimeInterval? = nil,
        childResults: [PurposeCompositionEvaluation] = [],
        blockingIndex: Int? = nil,
        blockingReason: String? = nil
    ) {
        self.composition = composition
        self.status = status
        self.score = max(0.0, min(1.0, score))
        self.satisfiedPurposeRefs = Self.stableUnique(satisfiedPurposeRefs)
        self.missingPurposeRefs = Self.stableUnique(missingPurposeRefs)
        self.completedAt = completedAt
        self.childResults = childResults
        self.blockingIndex = blockingIndex
        self.blockingReason = blockingReason
    }

    public var isSatisfied: Bool {
        status == .satisfied
    }

    static func stableUnique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        var result = [String]()
        for value in values where !seen.contains(value) {
            seen.insert(value)
            result.append(value)
        }
        return result
    }
}

public indirect enum PurposeComposition: Codable, Equatable {
    case purpose(PurposeCompositionLeaf)
    case allOf([PurposeComposition])
    case anyOf([PurposeComposition])
    case sequence([PurposeComposition])
    case atLeast(requiredCount: Int, children: [PurposeComposition])
    /// The negation node: turns one purpose from positive to negative. «Send
    /// before yes» becomes «do not send before yes».
    ///
    /// It is satisfied only by evidence that the purpose was *not* fulfilled.
    /// When nothing is known about the purpose, nothing is known about its
    /// negation either: silence never makes a prohibition count as kept.
    case not(PurposeComposition)

    enum CodingKeys: String, CodingKey {
        case type
        case purposeRef
        case name
        case children
        case requiredCount
    }

    enum CompositionType: String, Codable {
        case purpose
        case allOf
        case anyOf
        case sequence
        case atLeast
        case not
    }

    public static func leaf(_ purposeRef: String, name: String? = nil) -> PurposeComposition {
        .purpose(PurposeCompositionLeaf(purposeRef: purposeRef, name: name))
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(CompositionType.self, forKey: .type)
        switch type {
        case .purpose:
            self = .purpose(
                PurposeCompositionLeaf(
                    purposeRef: try container.decode(String.self, forKey: .purposeRef),
                    name: try container.decodeIfPresent(String.self, forKey: .name)
                )
            )
        case .allOf:
            self = .allOf(try container.decode([PurposeComposition].self, forKey: .children))
        case .anyOf:
            self = .anyOf(try container.decode([PurposeComposition].self, forKey: .children))
        case .sequence:
            self = .sequence(try container.decode([PurposeComposition].self, forKey: .children))
        case .atLeast:
            self = .atLeast(
                requiredCount: try container.decode(Int.self, forKey: .requiredCount),
                children: try container.decode([PurposeComposition].self, forKey: .children)
            )
        case .not:
            let children = try container.decode([PurposeComposition].self, forKey: .children)
            guard children.count == 1, let child = children.first else {
                throw Swift.DecodingError.dataCorruptedError(
                    forKey: .children,
                    in: container,
                    debugDescription: "not takes exactly one child, found \(children.count)"
                )
            }
            self = .not(child)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .purpose(let leaf):
            try container.encode(CompositionType.purpose, forKey: .type)
            try container.encode(leaf.purposeRef, forKey: .purposeRef)
            try container.encodeIfPresent(leaf.name, forKey: .name)
        case .allOf(let children):
            try container.encode(CompositionType.allOf, forKey: .type)
            try container.encode(children, forKey: .children)
        case .anyOf(let children):
            try container.encode(CompositionType.anyOf, forKey: .type)
            try container.encode(children, forKey: .children)
        case .sequence(let children):
            try container.encode(CompositionType.sequence, forKey: .type)
            try container.encode(children, forKey: .children)
        case .atLeast(let requiredCount, let children):
            try container.encode(CompositionType.atLeast, forKey: .type)
            try container.encode(requiredCount, forKey: .requiredCount)
            try container.encode(children, forKey: .children)
        case .not(let child):
            try container.encode(CompositionType.not, forKey: .type)
            try container.encode([child], forKey: .children)
        }
    }

    public func evaluate(in context: PurposeCompositionEvaluationContext) -> PurposeCompositionEvaluation {
        switch self {
        case .purpose(let leaf):
            return evaluateLeaf(leaf, in: context)
        case .allOf(let children):
            return evaluateAll(children, in: context)
        case .anyOf(let children):
            return evaluateAny(children, in: context)
        case .sequence(let children):
            return evaluateSequence(children, in: context)
        case .atLeast(let requiredCount, let children):
            return evaluateAtLeast(requiredCount: requiredCount, children: children, in: context)
        case .not(let child):
            return evaluateNot(child, in: context)
        }
    }

    /// What the evidence says: fulfilled, refuted, or nothing yet.
    ///
    /// `evaluate(in:)` reports a purpose without evidence and a purpose shown
    /// not to be fulfilled alike, as `unsatisfied`. A negation has to tell them
    /// apart, so the three values are kept here.
    public func verdict(in context: PurposeCompositionEvaluationContext) -> PurposeCompositionVerdict {
        if evaluate(in: context).isSatisfied { return .fulfilled }
        return refutation(in: context) == nil ? .unknown : .refuted
    }

    public var leafPurposeRefs: [String] {
        switch self {
        case .purpose(let leaf):
            return [leaf.purposeRef]
        case .allOf(let children), .anyOf(let children), .sequence(let children):
            return PurposeCompositionEvaluation.stableUnique(children.flatMap(\.leafPurposeRefs))
        case .atLeast(_, let children):
            return PurposeCompositionEvaluation.stableUnique(children.flatMap(\.leafPurposeRefs))
        case .not(let child):
            return child.leafPurposeRefs
        }
    }

    /// The leaves that stand under an odd number of negations: what must not
    /// be fulfilled. They are never something to strive for or be rewarded for.
    public var negatedLeafPurposeRefs: [String] {
        PurposeCompositionEvaluation.stableUnique(leaves(negated: true, under: false))
    }

    /// The leaves that are to be fulfilled.
    public var affirmedLeafPurposeRefs: [String] {
        PurposeCompositionEvaluation.stableUnique(leaves(negated: false, under: false))
    }

    private func leaves(negated wanted: Bool, under negated: Bool) -> [String] {
        switch self {
        case .purpose(let leaf):
            return negated == wanted ? [leaf.purposeRef] : []
        case .allOf(let children), .anyOf(let children), .sequence(let children), .atLeast(_, let children):
            return children.flatMap { $0.leaves(negated: wanted, under: negated) }
        case .not(let child):
            return child.leaves(negated: wanted, under: !negated)
        }
    }

    /// Evidence that this is *not* fulfilled, with the time it was settled.
    /// Nil when it is fulfilled or when nothing is known.
    private func refutation(in context: PurposeCompositionEvaluationContext) -> Refutation? {
        switch self {
        case .purpose(let leaf):
            // A later failure does not undo what was done: a message that was
            // sent stays sent. A new attempt reopens the question.
            guard context.latestResolution(for: leaf.purposeRef) == nil,
                  let failed = context.latestResolution(for: leaf.purposeRef, status: .failed) else { return nil }
            if let started = context.latestResolution(for: leaf.purposeRef, status: .started),
               started.resolvedAt > failed.resolvedAt { return nil }
            return Refutation(at: failed.resolvedAt)
        case .allOf(let children):
            return children.compactMap { $0.refutation(in: context) }.min { $0.sortKey < $1.sortKey }
        case .sequence(let children):
            if let refuted = children.compactMap({ $0.refutation(in: context) }).min(by: { $0.sortKey < $1.sortKey }) {
                return refuted
            }
            let result = evaluateSequence(children, in: context)
            guard result.blockingReason == "outOfOrderResolution",
                  result.childResults.allSatisfy(\.isSatisfied) else { return nil }
            return Refutation(at: result.childResults.compactMap(\.completedAt).max())
        case .anyOf(let children):
            return Self.refutation(ofAtLeast: 1, children: children, in: context)
        case .atLeast(let requiredCount, let children):
            return Self.refutation(ofAtLeast: requiredCount, children: children, in: context)
        case .not(let child):
            let result = child.evaluate(in: context)
            return result.isSatisfied ? Refutation(at: result.completedAt) : nil
        }
    }

    /// At least `required` is refuted when too few children are left that can
    /// still be fulfilled. A count that no evidence could ever meet refutes
    /// nothing, so its negation is not satisfied for free.
    private static func refutation(
        ofAtLeast required: Int,
        children: [PurposeComposition],
        in context: PurposeCompositionEvaluationContext
    ) -> Refutation? {
        guard required > 0, required <= children.count else { return nil }
        let refuted = children.compactMap { $0.refutation(in: context) }.sorted { $0.sortKey < $1.sortKey }
        let enough = children.count - required + 1
        guard refuted.count >= enough else { return nil }
        return refuted[enough - 1]
    }

    private struct Refutation {
        var at: TimeInterval?
        var sortKey: TimeInterval { at ?? -.infinity }
    }

    /// Whether a fulfilled negated part is what settles this as not fulfilled.
    func isBroken(in context: PurposeCompositionEvaluationContext) -> Bool {
        verdict(in: context) == .refuted
            && negatedLeafPurposeRefs.contains { context.latestResolution(for: $0) != nil }
    }

    private func evaluateNot(
        _ child: PurposeComposition,
        in context: PurposeCompositionEvaluationContext
    ) -> PurposeCompositionEvaluation {
        let childResult = child.evaluate(in: context)
        if childResult.isSatisfied {
            return PurposeCompositionEvaluation(
                composition: self,
                status: .unsatisfied,
                score: 0.0,
                satisfiedPurposeRefs: [],
                missingPurposeRefs: [],
                childResults: [childResult],
                blockingIndex: 0,
                blockingReason: Self.negatedPurposeFulfilled
            )
        }
        guard let refutation = child.refutation(in: context) else {
            return PurposeCompositionEvaluation(
                composition: self,
                status: .unsatisfied,
                score: 0.0,
                satisfiedPurposeRefs: [],
                missingPurposeRefs: child.leafPurposeRefs.filter {
                    PurposeComposition.leaf($0).verdict(in: context) == .unknown
                },
                childResults: [childResult],
                blockingIndex: 0,
                blockingReason: Self.missingNegationEvidence
            )
        }
        // The negated purpose is not listed as satisfied; only what a double
        // negation affirms is.
        let affirmed = Set(affirmedLeafPurposeRefs)
        return PurposeCompositionEvaluation(
            composition: self,
            status: .satisfied,
            score: 1.0,
            satisfiedPurposeRefs: affirmed.filter {
                PurposeComposition.leaf($0).verdict(in: context) == .fulfilled
            }.sorted(),
            missingPurposeRefs: [],
            completedAt: refutation.at,
            childResults: [childResult]
        )
    }

    /// Blocking reason: the purpose that must not happen has happened.
    public static let negatedPurposeFulfilled = "negatedPurposeFulfilled"
    /// Blocking reason: nobody has shown whether it happened or not.
    public static let missingNegationEvidence = "missingNegationEvidence"

    private func evaluateLeaf(
        _ leaf: PurposeCompositionLeaf,
        in context: PurposeCompositionEvaluationContext
    ) -> PurposeCompositionEvaluation {
        guard let record = context.latestResolution(for: leaf.purposeRef) else {
            return PurposeCompositionEvaluation(
                composition: self,
                status: .unsatisfied,
                score: 0.0,
                satisfiedPurposeRefs: [],
                missingPurposeRefs: [leaf.purposeRef],
                blockingReason: "missingPurposeResolution"
            )
        }

        return PurposeCompositionEvaluation(
            composition: self,
            status: .satisfied,
            score: 1.0,
            satisfiedPurposeRefs: [leaf.purposeRef],
            missingPurposeRefs: [],
            completedAt: record.resolvedAt
        )
    }

    private func evaluateAll(
        _ children: [PurposeComposition],
        in context: PurposeCompositionEvaluationContext
    ) -> PurposeCompositionEvaluation {
        let childResults = children.map { $0.evaluate(in: context) }
        guard !childResults.isEmpty else {
            return PurposeCompositionEvaluation(
                composition: self,
                status: .satisfied,
                score: 1.0,
                satisfiedPurposeRefs: [],
                missingPurposeRefs: [],
                childResults: []
            )
        }

        let satisfiedCount = childResults.filter(\.isSatisfied).count
        let score = childResults.map(\.score).reduce(0.0, +) / Double(childResults.count)
        let status = statusForSatisfiedCount(satisfiedCount, total: childResults.count)

        return PurposeCompositionEvaluation(
            composition: self,
            status: status,
            score: score,
            satisfiedPurposeRefs: childResults.flatMap(\.satisfiedPurposeRefs),
            missingPurposeRefs: childResults.flatMap(\.missingPurposeRefs),
            completedAt: childResults.compactMap(\.completedAt).max(),
            childResults: childResults,
            blockingIndex: status == .satisfied ? nil : childResults.firstIndex { !$0.isSatisfied },
            blockingReason: status == .satisfied ? nil : "requiredChildUnsatisfied"
        )
    }

    private func evaluateAny(
        _ children: [PurposeComposition],
        in context: PurposeCompositionEvaluationContext
    ) -> PurposeCompositionEvaluation {
        let childResults = children.map { $0.evaluate(in: context) }
        guard !childResults.isEmpty else {
            return PurposeCompositionEvaluation(
                composition: self,
                status: .unsatisfied,
                score: 0.0,
                satisfiedPurposeRefs: [],
                missingPurposeRefs: [],
                childResults: [],
                blockingReason: "noAlternatives"
            )
        }

        let hasSatisfiedChild = childResults.contains { $0.isSatisfied }
        let hasPartialChild = childResults.contains { $0.status == .partial }
        let status: PurposeCompositionStatus = hasSatisfiedChild ? .satisfied : (hasPartialChild ? .partial : .unsatisfied)

        return PurposeCompositionEvaluation(
            composition: self,
            status: status,
            score: childResults.map(\.score).max() ?? 0.0,
            satisfiedPurposeRefs: childResults.flatMap(\.satisfiedPurposeRefs),
            missingPurposeRefs: status == .satisfied ? [] : childResults.flatMap(\.missingPurposeRefs),
            completedAt: childResults
                .filter(\.isSatisfied)
                .compactMap(\.completedAt)
                .max(),
            childResults: childResults,
            blockingIndex: status == .satisfied ? nil : 0,
            blockingReason: status == .satisfied ? nil : "noAlternativeSatisfied"
        )
    }

    private func evaluateSequence(
        _ children: [PurposeComposition],
        in context: PurposeCompositionEvaluationContext
    ) -> PurposeCompositionEvaluation {
        let childResults = children.map { $0.evaluate(in: context) }
        guard !childResults.isEmpty else {
            return PurposeCompositionEvaluation(
                composition: self,
                status: .satisfied,
                score: 1.0,
                satisfiedPurposeRefs: [],
                missingPurposeRefs: [],
                childResults: []
            )
        }

        var previousCompletion: TimeInterval?
        var prefixSatisfiedCount = 0
        var blockingIndex: Int?
        var blockingReason: String?

        for (index, childResult) in childResults.enumerated() {
            guard childResult.isSatisfied, let completedAt = childResult.completedAt else {
                blockingIndex = index
                blockingReason = "requiredChildUnsatisfied"
                break
            }
            if let previousCompletion, completedAt < previousCompletion {
                blockingIndex = index
                blockingReason = "outOfOrderResolution"
                break
            }
            previousCompletion = completedAt
            prefixSatisfiedCount += 1
        }

        let score = Double(prefixSatisfiedCount) / Double(childResults.count)
        let status: PurposeCompositionStatus
        if blockingIndex == nil {
            status = .satisfied
        } else if prefixSatisfiedCount > 0 || childResults.contains(where: { $0.status == .partial }) {
            status = .partial
        } else {
            status = .unsatisfied
        }

        return PurposeCompositionEvaluation(
            composition: self,
            status: status,
            score: score,
            satisfiedPurposeRefs: childResults.flatMap(\.satisfiedPurposeRefs),
            missingPurposeRefs: childResults.flatMap(\.missingPurposeRefs),
            completedAt: status == .satisfied ? previousCompletion : nil,
            childResults: childResults,
            blockingIndex: blockingIndex,
            blockingReason: blockingReason
        )
    }

    private func evaluateAtLeast(
        requiredCount: Int,
        children: [PurposeComposition],
        in context: PurposeCompositionEvaluationContext
    ) -> PurposeCompositionEvaluation {
        let childResults = children.map { $0.evaluate(in: context) }
        let boundedRequiredCount = max(0, requiredCount)
        guard boundedRequiredCount > 0 else {
            return PurposeCompositionEvaluation(
                composition: self,
                status: .satisfied,
                score: 1.0,
                satisfiedPurposeRefs: childResults.flatMap(\.satisfiedPurposeRefs),
                missingPurposeRefs: [],
                completedAt: childResults.compactMap(\.completedAt).max(),
                childResults: childResults
            )
        }

        let satisfiedCount = childResults.filter(\.isSatisfied).count
        let status: PurposeCompositionStatus
        if satisfiedCount >= boundedRequiredCount {
            status = .satisfied
        } else if satisfiedCount > 0 || childResults.contains(where: { $0.status == .partial }) {
            status = .partial
        } else {
            status = .unsatisfied
        }

        return PurposeCompositionEvaluation(
            composition: self,
            status: status,
            score: min(1.0, Double(satisfiedCount) / Double(boundedRequiredCount)),
            satisfiedPurposeRefs: childResults.flatMap(\.satisfiedPurposeRefs),
            missingPurposeRefs: status == .satisfied ? [] : childResults.flatMap(\.missingPurposeRefs),
            completedAt: childResults
                .filter(\.isSatisfied)
                .compactMap(\.completedAt)
                .max(),
            childResults: childResults,
            blockingIndex: status == .satisfied ? nil : childResults.firstIndex { !$0.isSatisfied },
            blockingReason: status == .satisfied ? nil : "tooFewChildrenSatisfied"
        )
    }

    private func statusForSatisfiedCount(_ satisfiedCount: Int, total: Int) -> PurposeCompositionStatus {
        if satisfiedCount == total {
            return .satisfied
        }
        if satisfiedCount > 0 {
            return .partial
        }
        return .unsatisfied
    }
}

public extension Purpose {
    func evaluateComposition(in context: PurposeCompositionEvaluationContext) -> PurposeCompositionEvaluation {
        let expression = composition ?? .purpose(PurposeCompositionLeaf(self))
        return expression.evaluate(in: context)
    }
}
