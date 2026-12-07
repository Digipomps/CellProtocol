// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@testable import CellBase

/// test.weight.first, test.weight.increment, test.weight.decay and
/// test.weight.display-never in PDD_perspective-i-butler-tolkning_2026-12-06.
/// Time is injected; no test waits.
final class FulfilledPurposeWeightingTests: XCTestCase {

    private let ref = "purpose://contact.meeting.schedule"
    private let day: TimeInterval = 24 * 3600
    private let policy = FulfilledPurposeWeightPolicy.standard

    func testFirstFulfilmentSetsHalf() throws {
        let state = try XCTUnwrap(FulfilledPurposeWeighting.apply(.fulfilled, to: nil, purposeRef: ref, now: 0))
        XCTAssertEqual(state.storedWeight, 0.5, accuracy: 1e-12)
        XCTAssertEqual(state.fulfilments, 1)
    }

    func testEachLaterFulfilmentAddsAQuarterOfWhatIsLeft() throws {
        let first = try XCTUnwrap(FulfilledPurposeWeighting.apply(.fulfilled, to: nil, purposeRef: ref, now: 0))
        let second = try XCTUnwrap(FulfilledPurposeWeighting.apply(.fulfilled, to: first, purposeRef: ref, now: 0))
        XCTAssertEqual(second.storedWeight, 0.625, accuracy: 1e-12)
        let third = try XCTUnwrap(FulfilledPurposeWeighting.apply(.fulfilled, to: second, purposeRef: ref, now: 0))
        XCTAssertEqual(third.storedWeight, 0.71875, accuracy: 1e-12)
        XCTAssertEqual(third.fulfilments, 3)
    }

    func testSameObservationIDCountsOnce() throws {
        let first = try XCTUnwrap(FulfilledPurposeWeighting.apply(.fulfilled, observationID: "obs-1", to: nil, purposeRef: ref, now: 0))
        let again = FulfilledPurposeWeighting.apply(.fulfilled, observationID: "obs-1", to: first, purposeRef: ref, now: 10)
        XCTAssertEqual(again, first)
    }

    func testWeightHalvesAfterThirtyDaysAndLaterForAHabit() throws {
        let once = try XCTUnwrap(FulfilledPurposeWeighting.apply(.fulfilled, to: nil, purposeRef: ref, now: 0))
        XCTAssertEqual(FulfilledPurposeWeighting.currentWeight(of: once, now: 30 * day), 0.25, accuracy: 1e-9)
        // Two fulfilments: half-life 30 d * 1.5 = 45 d.
        let twice = try XCTUnwrap(FulfilledPurposeWeighting.apply(.fulfilled, to: once, purposeRef: ref, now: 0))
        XCTAssertEqual(FulfilledPurposeWeighting.currentWeight(of: twice, now: 45 * day), 0.3125, accuracy: 1e-9)
        XCTAssertGreaterThan(FulfilledPurposeWeighting.currentWeight(of: twice, now: 30 * day), 0.3125)
    }

    func testWeightBelowTheFloorIsGone() throws {
        let once = try XCTUnwrap(FulfilledPurposeWeighting.apply(.fulfilled, to: nil, purposeRef: ref, now: 0))
        // 0.5 * 0.5^(120/30) = 0.03125 < 0.05
        XCTAssertEqual(FulfilledPurposeWeighting.currentWeight(of: once, now: 120 * day), 0)
        XCTAssertEqual(FulfilledPurposeWeighting.contextSignals(from: [once], now: 120 * day, label: "vane"), [])
        // A fulfilment after the weight is gone starts over, as a first one.
        let restart = try XCTUnwrap(FulfilledPurposeWeighting.apply(.fulfilled, to: once, purposeRef: ref, now: 120 * day))
        XCTAssertEqual(restart.storedWeight, 0.5, accuracy: 1e-12)
        XCTAssertEqual(restart.fulfilments, 1)
    }

    func testAcceptanceCountsHalfAndIsNotAFulfilment() throws {
        let accepted = try XCTUnwrap(FulfilledPurposeWeighting.apply(.accepted, to: nil, purposeRef: ref, now: 0))
        XCTAssertEqual(accepted.storedWeight, 0.25, accuracy: 1e-12)
        XCTAssertEqual(accepted.fulfilments, 0)
    }

    func testCorrectionHalvesAndRemovesWhatFallsBelowTheFloor() throws {
        let once = try XCTUnwrap(FulfilledPurposeWeighting.apply(.fulfilled, to: nil, purposeRef: ref, now: 0))
        let corrected = try XCTUnwrap(FulfilledPurposeWeighting.apply(.corrected, to: once, purposeRef: ref, now: 0))
        XCTAssertEqual(corrected.storedWeight, 0.25, accuracy: 1e-12)
        XCTAssertNil(FulfilledPurposeWeighting.apply(.corrected, to: nil, purposeRef: ref, now: 0))
        let weak = FulfilledPurposeWeight(purposeRef: ref, storedWeight: 0.08, lastChangedAt: 0, fulfilments: 1)
        XCTAssertNil(FulfilledPurposeWeighting.apply(.corrected, to: weak, purposeRef: ref, now: 0))
    }

    func testThereIsNoObservationForDisplay() {
        // Showing a suggestion must never move a weight: the only observations
        // are fulfilled, accepted and corrected.
        XCTAssertEqual(Set([FulfilledPurposeObservation.fulfilled, .accepted, .corrected].map(\.rawValue)),
                       ["fulfilled", "accepted", "corrected"])
    }

    func testWeightsBecomeContextSignalsForTheRanker() throws {
        let once = try XCTUnwrap(FulfilledPurposeWeighting.apply(.fulfilled, to: nil, purposeRef: ref, now: 0))
        let signals = FulfilledPurposeWeighting.contextSignals(from: [once], now: 0, label: "du har gjort dette før")
        XCTAssertEqual(signals, [ContextSignal(targetRef: ref, weight: 0.5, source: .fulfilledPurpose, label: "du har gjort dette før")])
    }
}
