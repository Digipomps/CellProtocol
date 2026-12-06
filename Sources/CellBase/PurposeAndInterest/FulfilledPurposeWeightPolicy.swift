// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

/// How the weight of a purpose moves when the owner fulfils it, and how it
/// fades when they stop.
///
/// The first fulfilment sets the weight to `initialWeight`. Each later one adds
/// `increment` of what is left up to 1. Without new fulfilments the weight
/// halves every `halfLifeSeconds`, and each fulfilment stretches that half-life
/// by `halfLifeGrowth`, so a habit fades more slowly than a one-off. Below
/// `removalFloor` the weight is gone: nothing is kept forever.
///
/// Only a fulfilled purpose counts in full. An accepted suggestion may count
/// with `acceptedShare`; showing a suggestion never counts.
///
/// Defaults come from the simulation in
/// `PDD_perspective-i-butler-tolkning_2026-12-06` (T7).
public struct FulfilledPurposeWeightPolicy: Equatable, Sendable, Codable {
    public var initialWeight: Double
    public var increment: Double
    public var halfLifeSeconds: TimeInterval
    public var halfLifeGrowth: Double
    public var removalFloor: Double
    /// Share of the weight left after the owner corrects a wrong suggestion.
    public var correctionRetention: Double
    /// How much an accepted but not yet fulfilled suggestion counts (0...1).
    public var acceptedShare: Double

    public init(
        initialWeight: Double = 0.5,
        increment: Double = 0.25,
        halfLifeSeconds: TimeInterval = 30 * 24 * 3600,
        halfLifeGrowth: Double = 0.5,
        removalFloor: Double = 0.05,
        correctionRetention: Double = 0.5,
        acceptedShare: Double = 0.5
    ) {
        self.initialWeight = min(1.0, max(0.0, initialWeight))
        self.increment = min(1.0, max(0.0, increment))
        self.halfLifeSeconds = max(1.0, halfLifeSeconds)
        self.halfLifeGrowth = max(0.0, halfLifeGrowth)
        self.removalFloor = min(1.0, max(0.0, removalFloor))
        self.correctionRetention = min(1.0, max(0.0, correctionRetention))
        self.acceptedShare = min(1.0, max(0.0, acceptedShare))
    }

    public static let standard = FulfilledPurposeWeightPolicy()
}

/// The stored state for one purpose: what the weight was when it last moved.
public struct FulfilledPurposeWeight: Equatable, Sendable, Codable {
    public var purposeRef: String
    public var storedWeight: Double
    public var lastChangedAt: TimeInterval
    public var fulfilments: Int
    /// The observation that last moved the weight; a repeat is ignored.
    public var lastObservationID: String?

    public init(
        purposeRef: String,
        storedWeight: Double,
        lastChangedAt: TimeInterval,
        fulfilments: Int,
        lastObservationID: String? = nil
    ) {
        self.purposeRef = purposeRef
        self.storedWeight = min(1.0, max(0.0, storedWeight))
        self.lastChangedAt = lastChangedAt
        self.fulfilments = max(0, fulfilments)
        self.lastObservationID = lastObservationID
    }
}

public enum FulfilledPurposeObservation: String, Equatable, Sendable, Codable {
    /// The action carried through with this purpose declared.
    case fulfilled
    /// The owner accepted the suggestion; the outcome is not known yet.
    case accepted
    /// The owner said the suggestion was wrong.
    case corrected
}

public enum FulfilledPurposeWeighting {

    /// The weight as it stands at `now`, after fading. 0 when it has fallen
    /// below the removal floor.
    public static func currentWeight(
        of state: FulfilledPurposeWeight,
        now: TimeInterval,
        policy: FulfilledPurposeWeightPolicy = .standard
    ) -> Double {
        let elapsed = max(0.0, now - state.lastChangedAt)
        let halfLife = policy.halfLifeSeconds * (1 + policy.halfLifeGrowth * Double(max(0, state.fulfilments - 1)))
        let value = state.storedWeight * pow(0.5, elapsed / halfLife)
        return value >= policy.removalFloor ? value : 0.0
    }

    /// The state after one observation, or nil when nothing is left to keep.
    /// An observation with the id that last moved the weight changes nothing.
    public static func apply(
        _ observation: FulfilledPurposeObservation,
        observationID: String? = nil,
        to existing: FulfilledPurposeWeight?,
        purposeRef: String,
        now: TimeInterval,
        policy: FulfilledPurposeWeightPolicy = .standard
    ) -> FulfilledPurposeWeight? {
        if let observationID, let existing, existing.lastObservationID == observationID {
            return existing
        }
        let current = existing.map { currentWeight(of: $0, now: now, policy: policy) } ?? 0
        let priorFulfilments = current > 0 ? (existing?.fulfilments ?? 0) : 0

        switch observation {
        case .fulfilled, .accepted:
            let share = observation == .fulfilled ? 1.0 : policy.acceptedShare
            guard share > 0 else { return current > 0 ? existing : nil }
            let next: Double
            if current <= 0 {
                next = policy.initialWeight * share
            } else {
                next = current + policy.increment * share * (1 - current)
            }
            guard next >= policy.removalFloor else { return nil }
            return FulfilledPurposeWeight(
                purposeRef: purposeRef,
                storedWeight: next,
                lastChangedAt: now,
                fulfilments: priorFulfilments + (observation == .fulfilled ? 1 : 0),
                lastObservationID: observationID
            )
        case .corrected:
            let next = current * policy.correctionRetention
            guard next >= policy.removalFloor else { return nil }
            return FulfilledPurposeWeight(
                purposeRef: purposeRef,
                storedWeight: next,
                lastChangedAt: now,
                fulfilments: priorFulfilments,
                lastObservationID: observationID
            )
        }
    }

    /// The context signals a set of weights contributes at `now`.
    public static func contextSignals(
        from states: [FulfilledPurposeWeight],
        now: TimeInterval,
        policy: FulfilledPurposeWeightPolicy = .standard,
        label: String
    ) -> [ContextSignal] {
        states.compactMap { state in
            let weight = currentWeight(of: state, now: now, policy: policy)
            guard weight > 0 else { return nil }
            return ContextSignal(targetRef: state.purposeRef, weight: weight, source: .fulfilledPurpose, label: label)
        }
    }
}
