// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors
import Foundation

/// Producers describe context; they never infer that a scheduled activity happened.
public enum ContextProducerKind: String, Codable, Sendable { case place, presence, rhythm }
public enum ContextProducerError: Error { case invalidSelection, invalidSchedule, invalidState, missingStorageRoot, revisionExhausted }

public struct ContextSelection: Codable, Equatable, Sendable {
    public var labels: [String]
    public var validUntil: Date?
    public init(labels: [String], validUntil: Date? = nil) { self.labels = labels; self.validUntil = validUntil }
}

/// Weekdays use Calendar numbering (Sunday = 1). An overnight window belongs to its start day.
public struct ContextTimeWindow: Codable, Equatable, Sendable {
    public var label: String
    public var weekdays: [Int]
    public var startMinute: Int
    public var endMinute: Int
    public init(label: String, weekdays: [Int], startMinute: Int, endMinute: Int) {
        self.label = label; self.weekdays = weekdays; self.startMinute = startMinute; self.endMinute = endMinute
    }
}
public struct ContextRhythm: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var timeZone: String
    public var windows: [ContextTimeWindow]
    public init(enabled: Bool = true, timeZone: String, windows: [ContextTimeWindow]) {
        self.enabled = enabled; self.timeZone = timeZone; self.windows = windows
    }
    public func validate() throws {
        guard TimeZone(identifier: timeZone) != nil, windows.count <= 64,
              windows.allSatisfy({ validContextLabel($0.label) && !$0.weekdays.isEmpty &&
                  Set($0.weekdays).count == $0.weekdays.count && $0.weekdays.allSatisfy({ (1...7).contains($0) }) &&
                  (0..<1440).contains($0.startMinute) && (0...1440).contains($0.endMinute) && $0.startMinute != $0.endMinute })
        else { throw ContextProducerError.invalidSchedule }
    }
    /// Half-open intervals. Missing wall times advance to the next valid time;
    /// repeated wall times use the first occurrence, consistently for start and end.
    public func evaluate(at now: Date) throws -> (labels: [String], nextBoundary: Date) {
        try validate()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: timeZone)!
        let today = calendar.startOfDay(for: now)
        var labels = Set<String>()
        var boundaries: [Date] = []
        for offset in -1...8 {
            guard let day = calendar.date(byAdding: .day, value: offset, to: today) else { continue }
            for window in windows where window.weekdays.contains(calendar.component(.weekday, from: day)) {
                let endOffset = window.endMinute <= window.startMinute || window.endMinute == 1440 ? 1 : 0
                guard let endDay = calendar.date(byAdding: .day, value: endOffset, to: day),
                      let start = calendar.date(bySettingHour: window.startMinute / 60, minute: window.startMinute % 60,
                                                second: 0, of: day, matchingPolicy: .nextTime, repeatedTimePolicy: .first),
                      let end = calendar.date(bySettingHour: (window.endMinute % 1440) / 60, minute: window.endMinute % 60,
                                              second: 0, of: endDay, matchingPolicy: .nextTime, repeatedTimePolicy: .first), end > start
                else { continue }
                if start <= now && now < end { labels.insert(window.label) }
                if start > now { boundaries.append(start) }
                if end > now { boundaries.append(end) }
            }
        }
        // A configured empty calendar is known empty; renew its evidence once a day.
        return (labels.sorted(), boundaries.min() ?? now.addingTimeInterval(86400))
    }
}
private func validContextLabel(_ label: String) -> Bool {
    !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && label.utf8.count <= 256
}

/// Pure transition engine. The Cell persists a candidate before publishing it.
public struct ContextProducerState: Codable, Equatable, Sendable {
    public private(set) var kind: ContextProducerKind
    public private(set) var selection: ContextSelection?
    public private(set) var rhythm: ContextRhythm?
    public private(set) var observation: ContextObservation
    public init(kind: ContextProducerKind) {
        self.kind = kind
        observation = ContextObservation(revision: 0, observedAt: Date(timeIntervalSince1970: 0),
            validUntil: Date(timeIntervalSince1970: 1), transition: "snapshot", labels: [])
    }
    public func validate(at now: Date, kind expected: ContextProducerKind) throws {
        guard kind == expected, (kind == .rhythm ? selection == nil : rhythm == nil) else { throw ContextProducerError.invalidState }
        try observation.validate(now: now)
        if let rhythm { try rhythm.validate() }
        if let selection {
            guard let expiry = selection.validUntil, expiry.timeIntervalSince1970.isFinite,
                  !selection.labels.isEmpty, selection.labels.count <= (kind == .place ? 1 : 16),
                  selection.labels.allSatisfy(validContextLabel), Set(selection.labels).count == selection.labels.count
            else { throw ContextProducerError.invalidState }
        }
    }
    @discardableResult public mutating func select(_ value: ContextSelection, at now: Date) throws -> Bool {
        guard kind != .rhythm, value.labels.count <= (kind == .place ? 1 : 16),
              value.labels.allSatisfy(validContextLabel), Set(value.labels).count == value.labels.count
        else { throw ContextProducerError.invalidSelection }
        if !value.labels.isEmpty {
            guard let end = value.validUntil, end.timeIntervalSince1970.isFinite, end > now,
                  end <= now.addingTimeInterval(86400 * 7) else { throw ContextProducerError.invalidSelection }
        }
        let next = value.labels.isEmpty ? nil : ContextSelection(labels: value.labels.sorted(), validUntil: value.validUntil)
        guard next != selection else { return try refresh(at: now) }
        selection = next
        return try refresh(at: now)
    }
    @discardableResult public mutating func configure(_ value: ContextRhythm, at now: Date) throws -> Bool {
        guard kind == .rhythm else { throw ContextProducerError.invalidSchedule }
        try value.validate()
        guard value != rhythm else { return try refresh(at: now) }
        guard observation.configurationRevision < Int.max else { throw ContextProducerError.revisionExhausted }
        rhythm = value
        observation.configurationRevision += 1
        return try refresh(at: now, configurationChanged: true)
    }
    @discardableResult public mutating func refresh(at now: Date, configurationChanged: Bool = false) throws -> Bool {
        var labels: [String] = []
        var expiry: Date?
        if let rhythm, rhythm.enabled {
            let result = try rhythm.evaluate(at: now); labels = result.labels; expiry = result.nextBoundary
            // Do not renew a known-empty schedule on every read.
            if rhythm.windows.isEmpty, observation.validUntil > now, !configurationChanged { expiry = observation.validUntil }
        } else if let selected = selection, let end = selected.validUntil, end > now {
            labels = selected.labels; expiry = end
        } else { selection = nil }
        if let expiry {
            guard configurationChanged || observation.labels != labels || observation.validUntil != expiry else { return false }
        } else if !configurationChanged && observation.labels.isEmpty && observation.validUntil <= now { return false }
        guard observation.revision < Int.max else { throw ContextProducerError.revisionExhausted }
        let known = expiry != nil
        observation = ContextObservation(revision: observation.revision + 1,
            observedAt: known ? now : now.addingTimeInterval(-1), validUntil: expiry ?? now,
            transition: configurationChanged ? "configurationChanged" : (known && labels == observation.labels ? "snapshot" : (labels.isEmpty ? "left" : "entered")),
            labels: labels, configurationRevision: observation.configurationRevision)
        return true
    }
    public func nextWake(after now: Date) -> Date? { observation.validUntil > now ? observation.validUntil : nil }
}
