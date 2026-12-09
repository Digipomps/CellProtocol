// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
@testable import CellBase

/// test.compose.weight in PDD_perspective-i-butler-tolkning_2026-12-06: a
/// composed purpose is fulfilled when its parts are, once per completed round,
/// and that fulfilment moves its weight like any other.
final class ComposedPurposeFulfilmentTests: XCTestCase {

    private let a = "purpose://t.a"
    private let b = "purpose://t.b"
    private let c = "purpose://t.c"
    private let both = "purpose://t.both"

    private func done(_ ref: String, _ at: TimeInterval) -> PurposeResolutionRecord {
        PurposeResolutionRecord(purposeRef: ref, resolvedAt: at)
    }

    private func times(_ records: [PurposeResolutionRecord]) -> [TimeInterval] {
        records.map(\.resolvedAt)
    }

    func testAllOfIsFulfilledWhenTheLastPartIsAndOncePerRound() {
        let composed = [ComposedPurpose(purposeRef: both, composition: .allOf([.leaf(a), .leaf(b)]))]

        XCTAssertEqual(ComposedPurposeFulfilment.fulfilments(of: composed, from: [done(a, 10)]), [])

        let once = ComposedPurposeFulfilment.fulfilments(of: composed, from: [done(a, 10), done(b, 20)])
        XCTAssertEqual(once.map(\.purposeRef), [both])
        XCTAssertEqual(times(once), [20])

        // A third fulfilment of one part does not complete a new round.
        let stillOnce = ComposedPurposeFulfilment.fulfilments(of: composed, from: [done(a, 10), done(b, 20), done(a, 30)])
        XCTAssertEqual(times(stillOnce), [20])

        let twice = ComposedPurposeFulfilment.fulfilments(
            of: composed,
            from: [done(b, 40), done(a, 10), done(b, 20), done(a, 30)]
        )
        XCTAssertEqual(times(twice), [20, 40])
    }

    func testAnyOfQuorumAndSequence() {
        let one = [ComposedPurpose(purposeRef: both, composition: .anyOf([.leaf(a), .leaf(b)]))]
        XCTAssertEqual(times(ComposedPurposeFulfilment.fulfilments(of: one, from: [done(b, 5), done(a, 9)])), [5, 9])

        let two = [ComposedPurpose(
            purposeRef: both,
            composition: .atLeast(requiredCount: 2, children: [.leaf(a), .leaf(b), .leaf(c)])
        )]
        XCTAssertEqual(times(ComposedPurposeFulfilment.fulfilments(of: two, from: [done(c, 5), done(a, 9), done(b, 12)])), [9])

        let ordered = [ComposedPurpose(purposeRef: both, composition: .sequence([.leaf(a), .leaf(b)]))]
        XCTAssertEqual(ComposedPurposeFulfilment.fulfilments(of: ordered, from: [done(b, 5), done(a, 9)]), [])
        XCTAssertEqual(times(ComposedPurposeFulfilment.fulfilments(of: ordered, from: [done(b, 5), done(a, 9), done(b, 12)])), [12])
    }

    func testOnlySucceededPartsCountAndUnrelatedPurposesAreIgnored() {
        let composed = [ComposedPurpose(purposeRef: both, composition: .allOf([.leaf(a), .leaf(b)]))]
        let records = [
            done(a, 10),
            PurposeResolutionRecord(purposeRef: b, status: .failed, resolvedAt: 20),
            done(c, 30),
        ]
        XCTAssertEqual(ComposedPurposeFulfilment.fulfilments(of: composed, from: records), [])

        // A composition that lists itself as a part is never fulfilled by itself.
        let circular = [ComposedPurpose(purposeRef: both, composition: .anyOf([.leaf(both), .leaf(a)]))]
        XCTAssertEqual(ComposedPurposeFulfilment.fulfilments(of: circular, from: [done(a, 10), done(both, 11)]), [])
    }

    func testDerivedFulfilmentMovesTheWeightOnceAndOnlyForTheComposedPurpose() throws {
        let composed = [ComposedPurpose(purposeRef: both, composition: .allOf([.leaf(a), .leaf(b)]))]
        let derived = ComposedPurposeFulfilment.fulfilments(of: composed, from: [done(a, 10), done(b, 20)])
        let policy = FulfilledPurposeWeightPolicy.standard

        let first = ComposedPurposeFulfilment.applying(derived, to: [], policy: policy)
        XCTAssertEqual(first.map(\.purposeRef), [both])
        XCTAssertEqual(try XCTUnwrap(first.first).storedWeight, policy.initialWeight, accuracy: 1e-9)
        XCTAssertEqual(first.first?.fulfilments, 1)

        // The same round applied again changes nothing.
        XCTAssertEqual(ComposedPurposeFulfilment.applying(derived, to: first, policy: policy), first)

        // A second round raises it.
        let again = ComposedPurposeFulfilment.fulfilments(
            of: composed,
            from: [done(a, 10), done(b, 20), done(a, 30), done(b, 40)]
        )
        let second = ComposedPurposeFulfilment.applying(again, to: [], policy: policy)
        XCTAssertEqual(second.first?.fulfilments, 2)
        XCTAssertGreaterThan(try XCTUnwrap(second.first).storedWeight, policy.initialWeight)
    }

    func testWorksOnACompositionResolvedFromTheRegister() throws {
        let nodes = [
            PurposeCompositionNode(purposeRef: "purpose://t"),
            PurposeCompositionNode(purposeRef: a, parentRef: "purpose://t"),
            PurposeCompositionNode(purposeRef: b, parentRef: "purpose://t"),
            PurposeCompositionNode(
                purposeRef: both,
                parentRef: "purpose://t",
                composition: PurposeCompositionDeclaration(kind: "allOf", members: [a, b])
            ),
        ]
        let composed = [ComposedPurpose(purposeRef: both, composition: try PurposeComposition.resolved(for: both, in: nodes))]
        XCTAssertEqual(times(ComposedPurposeFulfilment.fulfilments(of: composed, from: [done(b, 3), done(a, 7)])), [7])
    }
}
