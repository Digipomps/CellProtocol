// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors
import XCTest
@testable import CellBase

final class ContextProducerTests: XCTestCase {
    private func date(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }
    private let everyDay = Array(1...7)

    func testManualPlaceDeduplicatesAndExpiresToUnknown() throws {
        let now = date("2026-12-07T08:00:00Z")
        var source = ContextProducerState(kind: .place)
        let selection = ContextSelection(labels: ["home"], validUntil: now.addingTimeInterval(60))
        XCTAssertTrue(try source.select(selection, at: now))
        XCTAssertFalse(try source.select(selection, at: now.addingTimeInterval(1)))
        XCTAssertEqual(source.observation.revision, 1)
        XCTAssertEqual(source.observation.labels, ["home"])
        XCTAssertFalse(try source.refresh(at: now.addingTimeInterval(59)))
        XCTAssertTrue(try source.refresh(at: now.addingTimeInterval(60)))
        XCTAssertEqual(source.observation.labels, [])
        XCTAssertEqual(source.observation.transition, "left")
        XCTAssertLessThanOrEqual(source.observation.validUntil, now.addingTimeInterval(60))
        XCTAssertNil(source.nextWake(after: now.addingTimeInterval(60)))
        XCTAssertFalse(try source.refresh(at: now.addingTimeInterval(61)))
        try source.observation.validate(now: now.addingTimeInterval(61))
    }
    func testManualClearAndPresenceAreIndependentOfRelationships() throws {
        let now = date("2026-12-07T08:00:00Z")
        var place = ContextProducerState(kind: .place)
        XCTAssertThrowsError(try place.select(.init(labels: ["home", "office"], validUntil: now.addingTimeInterval(10)), at: now))
        var presence = ContextProducerState(kind: .presence)
        XCTAssertTrue(try presence.select(.init(labels: ["physical:family", "digital:colleagues"], validUntil: now.addingTimeInterval(10)), at: now))
        XCTAssertEqual(presence.observation.labels, ["digital:colleagues", "physical:family"])
        XCTAssertTrue(try presence.select(.init(labels: []), at: now.addingTimeInterval(1)))
        XCTAssertTrue(presence.observation.labels.isEmpty)
        XCTAssertNil(presence.selection)
        XCTAssertThrowsError(try presence.select(.init(labels: ["home"]), at: now))
        XCTAssertThrowsError(try presence.select(.init(labels: ["home"], validUntil: now), at: now))
        XCTAssertThrowsError(try presence.select(.init(labels: ["home", "home"], validUntil: now.addingTimeInterval(5)), at: now))
    }
    func testHalfOpenBreakfastAndLunchUseSelectedTimeZone() throws {
        let rhythm = ContextRhythm(timeZone: "Europe/Oslo", windows: [
            .init(label: "breakfast-time", weekdays: everyDay, startMinute: 420, endMinute: 480),
            .init(label: "lunch-time", weekdays: everyDay, startMinute: 720, endMinute: 780)])
        XCTAssertEqual(try rhythm.evaluate(at: date("2026-12-07T06:00:00Z")).labels, ["breakfast-time"])
        XCTAssertEqual(try rhythm.evaluate(at: date("2026-12-07T07:00:00Z")).labels, [])
        XCTAssertEqual(try rhythm.evaluate(at: date("2026-12-07T11:00:00Z")).labels, ["lunch-time"])
        XCTAssertEqual(try rhythm.evaluate(at: date("2026-12-07T11:00:00Z")).nextBoundary, date("2026-12-07T12:00:00Z"))
    }
    func testOvernightWindowBelongsToStartWeekday() throws {
        let rhythm = ContextRhythm(timeZone: "UTC", windows: [.init(label: "night", weekdays: [6], startMinute: 1320, endMinute: 120)])
        XCTAssertEqual(try rhythm.evaluate(at: date("2026-12-05T01:59:59Z")).labels, ["night"])
        XCTAssertEqual(try rhythm.evaluate(at: date("2026-12-05T02:00:00Z")).labels, [])
        XCTAssertEqual(try rhythm.evaluate(at: date("2026-12-06T01:00:00Z")).labels, [])
    }
    func testDSTAndMidnightBoundaries() throws {
        let spring = ContextRhythm(timeZone: "Europe/Oslo", windows: [.init(label: "morning", weekdays: everyDay, startMinute: 150, endMinute: 240)])
        XCTAssertEqual(try spring.evaluate(at: date("2026-03-29T01:00:00Z")).labels, ["morning"])
        XCTAssertEqual(try spring.evaluate(at: date("2026-03-29T01:00:00Z")).nextBoundary, date("2026-03-29T02:00:00Z"))
        let autumn = ContextRhythm(timeZone: "Europe/Oslo", windows: [.init(label: "morning", weekdays: everyDay, startMinute: 120, endMinute: 180)])
        XCTAssertEqual(try autumn.evaluate(at: date("2026-10-25T01:30:00Z")).labels, ["morning"])
        let midnight = ContextRhythm(timeZone: "UTC", windows: [.init(label: "evening", weekdays: everyDay, startMinute: 1380, endMinute: 1440)])
        XCTAssertEqual(try midnight.evaluate(at: date("2026-12-07T23:59:59Z")).nextBoundary, date("2026-12-08T00:00:00Z"))
        XCTAssertEqual(try midnight.evaluate(at: date("2026-12-08T00:00:00Z")).labels, [])
    }
    func testConfigurationRevisionAndDisabledUnknown() throws {
        let now = date("2026-12-07T08:00:00Z")
        var source = ContextProducerState(kind: .rhythm)
        var rhythm = ContextRhythm(timeZone: "UTC", windows: [.init(label: "workday", weekdays: everyDay, startMinute: 480, endMinute: 1020)])
        XCTAssertTrue(try source.configure(rhythm, at: now))
        XCTAssertFalse(try source.configure(rhythm, at: now.addingTimeInterval(1)))
        XCTAssertEqual(source.observation.configurationRevision, 1)
        rhythm.enabled = false
        XCTAssertTrue(try source.configure(rhythm, at: now.addingTimeInterval(2)))
        XCTAssertEqual(source.observation.configurationRevision, 2)
        XCTAssertEqual(source.observation.labels, [])
        XCTAssertNil(source.nextWake(after: now.addingTimeInterval(2)))
        XCTAssertThrowsError(try source.select(.init(labels: ["meal"], validUntil: now.addingTimeInterval(10)), at: now))
    }
    func testEmptyCalendarRemainsKnownAndDoesNotEmitOnEveryRead() throws {
        let now = date("2026-12-07T08:00:00Z")
        var source = ContextProducerState(kind: .rhythm)
        try source.configure(.init(timeZone: "UTC", windows: []), at: now)
        XCTAssertFalse(try source.refresh(at: now.addingTimeInterval(1)))
        XCTAssertGreaterThan(source.observation.validUntil, now)
        XCTAssertTrue(try source.refresh(at: now.addingTimeInterval(86400)))
    }
    func testInvalidSchedulesRejected() {
        XCTAssertThrowsError(try ContextRhythm(timeZone: "No/Such_Zone", windows: []).validate())
        for window in [ContextTimeWindow(label: "", weekdays: [1], startMinute: 0, endMinute: 60),
                       .init(label: "x", weekdays: [0], startMinute: 0, endMinute: 60),
                       .init(label: "x", weekdays: [1], startMinute: 60, endMinute: 60)] {
            XCTAssertThrowsError(try ContextRhythm(timeZone: "UTC", windows: [window]).validate())
        }
    }
    func testRestoredManualStateDoesNotExtendEvidenceAndPerspectiveExpiresIt() throws {
        let now = date("2026-12-07T08:00:00Z")
        var source = ContextProducerState(kind: .place)
        try source.select(.init(labels: ["home"], validUntil: now.addingTimeInterval(60)), at: now)
        var restored = try JSONDecoder().decode(ContextProducerState.self, from: JSONEncoder().encode(source))
        XCTAssertEqual(restored, source)
        XCTAssertFalse(try restored.refresh(at: now.addingTimeInterval(1)))
        let configuration = ContextConfiguration(sources: [.init(sourceID: "place", endpoint: "cell:///PlaceContext")], rules: [])
        var perspective = PerspectiveContextState(configuration: configuration)
        _ = try perspective.ingest(source.observation, sourceID: "place", eventID: "one", snapshot: true, now: now)
        XCTAssertEqual(perspective.decision(now: now).unknownSources, [])
        try restored.refresh(at: now.addingTimeInterval(60))
        _ = try perspective.ingest(restored.observation, sourceID: "place", eventID: "two", snapshot: false, now: now.addingTimeInterval(60))
        XCTAssertEqual(perspective.decision(now: now.addingTimeInterval(60)).unknownSources, ["place"])
        XCTAssertEqual(restored.observation.revision, 2)
    }
}
