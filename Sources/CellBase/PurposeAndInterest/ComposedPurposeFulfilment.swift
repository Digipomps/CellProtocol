// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

/// A purpose together with the composition its register node declares.
public struct ComposedPurpose: Codable, Equatable {
    public var purposeRef: String
    public var composition: PurposeComposition

    public init(purposeRef: String, composition: PurposeComposition) {
        self.purposeRef = purposeRef
        self.composition = composition
    }
}

/// When a composed purpose counts as fulfilled, worked out from when its parts
/// were.
///
/// A composed purpose is never observed directly: nobody "does" «both of
/// these». It is fulfilled the moment its composition is satisfied by parts
/// that were actually carried through. Each completed round counts once: after
/// a fulfilment the parts must be fulfilled anew before the composed purpose is
/// fulfilled again, so one old part cannot keep counting. The result feeds
/// `FulfilledPurposeWeighting` like any other fulfilment, and grants nothing.
public enum ComposedPurposeFulfilment {

    /// Metadata key marking a record as derived, with the composed purpose's
    /// stable observation id as value.
    public static let observationIDKey = "composedObservationID"

    /// The fulfilments of the composed purposes that follow from the part
    /// fulfilments, oldest first.
    ///
    /// - Parameters:
    ///   - composed: the composed purposes, with their parts resolved to leaves
    ///     (`PurposeComposition.resolved(for:in:)`).
    ///   - partFulfilments: what was actually carried through. Only succeeded
    ///     records count.
    public static func fulfilments(
        of composed: [ComposedPurpose],
        from partFulfilments: [PurposeResolutionRecord]
    ) -> [PurposeResolutionRecord] {
        var derived: [PurposeResolutionRecord] = []
        for purpose in composed {
            let parts = Set(purpose.composition.leafPurposeRefs)
            guard parts.isEmpty == false, parts.contains(purpose.purposeRef) == false else { continue }
            let relevant = partFulfilments
                .filter { $0.status == .succeeded && parts.contains($0.purposeRef) }
                .sorted { ($0.resolvedAt, $0.purposeRef) < ($1.resolvedAt, $1.purposeRef) }
            var round: [PurposeResolutionRecord] = []
            var index = 0
            while index < relevant.count {
                let moment = relevant[index].resolvedAt
                while index < relevant.count, relevant[index].resolvedAt == moment {
                    round.append(relevant[index])
                    index += 1
                }
                let evaluation = purpose.composition.evaluate(
                    in: PurposeCompositionEvaluationContext(evaluatedAt: moment, purposeResolutions: round)
                )
                guard evaluation.status == .satisfied else { continue }
                derived.append(
                    PurposeResolutionRecord(
                        purposeRef: purpose.purposeRef,
                        resolvedAt: moment,
                        metadata: [observationIDKey: observationID(purposeRef: purpose.purposeRef, at: moment)]
                    )
                )
                round = []
            }
        }
        return derived.sorted { ($0.resolvedAt, $0.purposeRef) < ($1.resolvedAt, $1.purposeRef) }
    }

    /// The same round always gets the same id, so applying it twice moves the
    /// weight once.
    public static func observationID(purposeRef: String, at moment: TimeInterval) -> String {
        "composed|\(purposeRef)|\(Int64((moment * 1000).rounded()))"
    }

    /// The weights after the derived fulfilments are added to `weights`.
    public static func applying(
        _ derived: [PurposeResolutionRecord],
        to weights: [FulfilledPurposeWeight],
        policy: FulfilledPurposeWeightPolicy = .standard
    ) -> [FulfilledPurposeWeight] {
        var byRef = Dictionary(weights.map { ($0.purposeRef, $0) }, uniquingKeysWith: { first, _ in first })
        for record in derived.sorted(by: { ($0.resolvedAt, $0.purposeRef) < ($1.resolvedAt, $1.purposeRef) }) {
            byRef[record.purposeRef] = FulfilledPurposeWeighting.apply(
                .fulfilled,
                observationID: record.metadata[observationIDKey],
                to: byRef[record.purposeRef],
                purposeRef: record.purposeRef,
                now: record.resolvedAt,
                policy: policy
            )
        }
        return byRef.values.sorted { $0.purposeRef < $1.purposeRef }
    }
}
