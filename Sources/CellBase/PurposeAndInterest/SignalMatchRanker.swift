// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

/// A signal from the owner's Perspective that speaks for a target: a known
/// entity in the text, an active state, an active purpose, or a purpose the
/// owner has fulfilled before. Context only ranks. It never grants access and
/// it never creates a suggestion without text evidence.
public struct ContextSignal: Equatable, Sendable, Codable {
    public enum Source: String, Equatable, Sendable, Codable {
        case entity
        case state
        case activePurpose
        case fulfilledPurpose
    }

    public var targetRef: String
    /// 0...1. Values outside are clamped.
    public var weight: Double
    public var source: Source
    /// Short owner-readable reason, shown in the evidence line. Must not carry
    /// anyone else's data.
    public var label: String

    public init(targetRef: String, weight: Double, source: Source, label: String) {
        self.targetRef = targetRef
        self.weight = min(1.0, max(0.0, weight))
        self.source = source
        self.label = label
    }
}

/// When to act, when to ask and when to admit the gap.
///
/// Defaults come from the simulation in
/// `PDD_perspective-i-butler-tolkning_2026-12-06` (T7): acting only when both
/// strength and margin are high took wrong actions from 27 % to 10 %.
public struct SignalMatchPolicy: Equatable, Sendable, Codable {
    /// Text score a target must reach on its own to count as understood.
    public var textThreshold: Double
    /// How much a context weight of 1.0 multiplies a text score when ranking.
    public var contextBoost: Double
    /// How much a context weight of 1.0 lowers `textThreshold` (0.5 = halves it).
    public var thresholdRelief: Double
    /// Act without asking only when strength (score / required score) is at least this ...
    public var actStrength: Double
    /// ... and the lead over the runner-up (1 - second / best, after boost) is at least this.
    public var actMargin: Double
    /// Below this strength there is too little to ask about.
    public var askStrength: Double
    /// Options on the choice card, the best one included.
    public var maxOptions: Int
    /// An option needs at least this share of `textThreshold` as its own text score.
    public var optionFloor: Double
    /// How many of the text-ranked targets context may reorder.
    public var rerankDepth: Int

    public init(
        textThreshold: Double,
        contextBoost: Double = 3.0,
        thresholdRelief: Double = 0.5,
        actStrength: Double = 1.25,
        actMargin: Double = 0.3,
        askStrength: Double = 0.5,
        maxOptions: Int = 3,
        optionFloor: Double = 0.3,
        rerankDepth: Int = 10
    ) {
        self.textThreshold = max(0.0, textThreshold)
        self.contextBoost = max(0.0, contextBoost)
        self.thresholdRelief = min(0.95, max(0.0, thresholdRelief))
        self.actStrength = max(0.0, actStrength)
        self.actMargin = min(1.0, max(0.0, actMargin))
        self.askStrength = max(0.0, askStrength)
        self.maxOptions = max(1, maxOptions)
        self.optionFloor = max(0.0, optionFloor)
        self.rerankDepth = max(1, rerankDepth)
    }

    /// The stricter rule for actions that cannot be undone (send, pay, share).
    public func strict() -> SignalMatchPolicy {
        var copy = self
        copy.actStrength = max(actStrength, 2.0)
        return copy
    }
}

public struct SignalMatchCandidate: Equatable, Sendable {
    public let targetRef: String
    public let textScore: Double
    public let contextWeight: Double
    /// `textScore * (1 + contextBoost * contextWeight)`; only for ranking.
    public let rankedScore: Double
    public let evidence: [String]
    /// Labels of the context signals that spoke for this target.
    public let contextLabels: [String]
    public let hasActionSignal: Bool
}

public enum SignalMatchOutcome: String, Equatable, Sendable, Codable {
    /// Confident enough to propose the action directly.
    case act
    /// Not confident: put `options` in front of the owner, with "none of these".
    case ask
    /// Too little to ask about.
    case unknown
}

public struct SignalMatchDecision: Equatable, Sendable {
    public let outcome: SignalMatchOutcome
    public let best: SignalMatchCandidate?
    /// For `.ask`: the best candidate first, then the closest alternatives.
    public let options: [SignalMatchCandidate]
    /// Best text score divided by the score required for that target.
    public let strength: Double
    /// Lead over the runner-up after context, 0...1.
    public let margin: Double
}

/// Turns text matches and Perspective context into one decision.
public enum SignalMatchRanker {

    public static func decide(
        textMatches: [TextSignalMatch],
        context: [ContextSignal] = [],
        policy: SignalMatchPolicy
    ) -> SignalMatchDecision {
        // No text evidence, no suggestion - whatever the context says.
        let ranked = textMatches
            .filter { $0.score > 0 }
            .sorted {
                if abs($0.score - $1.score) > 0.001 { return $0.score > $1.score }
                return $0.targetRef < $1.targetRef
            }
        guard ranked.isEmpty == false else {
            return SignalMatchDecision(outcome: .unknown, best: nil, options: [], strength: 0, margin: 0)
        }

        var weightByRef: [String: Double] = [:]
        var labelsByRef: [String: [String]] = [:]
        for signal in context where signal.weight > 0 {
            weightByRef[signal.targetRef] = max(weightByRef[signal.targetRef] ?? 0, signal.weight)
            if signal.label.isEmpty == false, labelsByRef[signal.targetRef]?.contains(signal.label) != true {
                labelsByRef[signal.targetRef, default: []].append(signal.label)
            }
        }

        let window = Array(ranked.prefix(policy.rerankDepth))
        let candidates: [SignalMatchCandidate] = window.map { match in
            let weight = weightByRef[match.targetRef] ?? 0
            return SignalMatchCandidate(
                targetRef: match.targetRef,
                textScore: match.score,
                contextWeight: weight,
                rankedScore: match.score * (1 + policy.contextBoost * weight),
                evidence: match.evidence,
                contextLabels: labelsByRef[match.targetRef] ?? [],
                hasActionSignal: match.hasActionSignal
            )
        }

        // The text winner stands unless a target with context catches up with it.
        var best = candidates[0]
        if best.contextWeight == 0 {
            if let lifted = candidates.first(where: { $0.contextWeight > 0 && $0.rankedScore >= best.textScore }) {
                best = lifted
            }
        }

        let required = max(1.0e-9, policy.textThreshold * (1 - policy.thresholdRelief * best.contextWeight))
        let strength = best.textScore / required
        let runnerUp = candidates.filter { $0.targetRef != best.targetRef }.map(\.rankedScore).max() ?? 0
        let margin = best.rankedScore > 0 ? max(0.0, 1 - runnerUp / best.rankedScore) : 0

        if strength >= policy.actStrength, margin >= policy.actMargin {
            return SignalMatchDecision(outcome: .act, best: best, options: [best], strength: strength, margin: margin)
        }
        if strength >= policy.askStrength {
            let floor = policy.optionFloor * policy.textThreshold
            let others = candidates
                .filter { $0.targetRef != best.targetRef && $0.textScore >= floor }
                .sorted {
                    if abs($0.rankedScore - $1.rankedScore) > 0.001 { return $0.rankedScore > $1.rankedScore }
                    return $0.targetRef < $1.targetRef
                }
            let options = [best] + Array(others.prefix(policy.maxOptions - 1))
            return SignalMatchDecision(outcome: .ask, best: best, options: options, strength: strength, margin: margin)
        }
        return SignalMatchDecision(outcome: .unknown, best: best, options: [], strength: strength, margin: margin)
    }
}
