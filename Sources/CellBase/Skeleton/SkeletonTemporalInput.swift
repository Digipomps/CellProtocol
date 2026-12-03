// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

// TimeInput and DateInput: typed scalar inputs with an explicit confirm step.
// Normative contract: Docs/SkeletonSpec/SKELETON-SPEC.md (skeleton-spec/1.0-utkast),
// sections "TimeInput" and "DateInput". This file holds the platform-independent
// part of that contract (parse, validate, payload); renderers only draw it.

// MARK: - Contract values

/// A local wall-clock time "HH:mm", 00:00–23:59. No time zone, no seconds.
public struct SkeletonLocalTime: Equatable, Comparable, Hashable, Sendable {
    public let hour: Int
    public let minute: Int

    public init?(hour: Int, minute: Int) {
        guard (0...23).contains(hour), (0...59).contains(minute) else { return nil }
        self.hour = hour
        self.minute = minute
    }

    /// Strict contract parse: exactly two digits, ":", two digits.
    public static func parse(_ text: String) -> SkeletonLocalTime? {
        let scalars = Array(text.unicodeScalars)
        guard scalars.count == 5, scalars[2] == ":" else { return nil }
        guard let h = asciiNumber(scalars[0..<2]), let m = asciiNumber(scalars[3..<5]) else { return nil }
        return SkeletonLocalTime(hour: h, minute: m)
    }

    public var minutesSinceMidnight: Int { hour * 60 + minute }
    public var contractString: String { String(format: "%02d:%02d", hour, minute) }

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.minutesSinceMidnight < rhs.minutesSinceMidnight }
}

/// A Gregorian calendar date "yyyy-MM-dd", year 0001–9999. No time zone.
public struct SkeletonLocalDate: Equatable, Comparable, Hashable, Sendable {
    public let year: Int
    public let month: Int
    public let day: Int

    public init?(year: Int, month: Int, day: Int) {
        guard (1...9999).contains(year), (1...12).contains(month) else { return nil }
        guard day >= 1, day <= Self.daysIn(month: month, year: year) else { return nil }
        self.year = year
        self.month = month
        self.day = day
    }

    /// Strict contract parse: four-digit year, two-digit month and day, "-" separators.
    public static func parse(_ text: String) -> SkeletonLocalDate? {
        let scalars = Array(text.unicodeScalars)
        guard scalars.count == 10, scalars[4] == "-", scalars[7] == "-" else { return nil }
        guard let y = asciiNumber(scalars[0..<4]),
              let m = asciiNumber(scalars[5..<7]),
              let d = asciiNumber(scalars[8..<10]) else { return nil }
        return SkeletonLocalDate(year: y, month: m, day: d)
    }

    public var contractString: String { String(format: "%04d-%02d-%02d", year, month, day) }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.year, lhs.month, lhs.day) < (rhs.year, rhs.month, rhs.day)
    }

    /// Proleptic Gregorian leap-year rule.
    public static func isLeapYear(_ year: Int) -> Bool {
        (year % 4 == 0 && year % 100 != 0) || year % 400 == 0
    }

    public static func daysIn(month: Int, year: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        case 2: return isLeapYear(year) ? 29 : 28
        default: return 0
        }
    }
}

private func asciiNumber(_ scalars: ArraySlice<Unicode.Scalar>) -> Int? {
    var value = 0
    for scalar in scalars {
        guard scalar.value >= 48, scalar.value <= 57 else { return nil }
        value = value * 10 + Int(scalar.value - 48)
    }
    return value
}

// MARK: - Errors and states

/// A problem in the skeleton itself. Confirm is blocked while any exists, and
/// the renderer shows it. Codes are the stable names used by conformance fixtures.
public enum SkeletonTemporalConfigurationError: Error, Equatable, Sendable {
    case invalidMin(String)
    case invalidMax(String)
    case minGreaterThanMax(min: String, max: String)
    case invalidMinuteStep(Int)

    public var code: String {
        switch self {
        case .invalidMin: return "invalidMin"
        case .invalidMax: return "invalidMax"
        case .minGreaterThanMax: return "minGreaterThanMax"
        case .invalidMinuteStep: return "invalidMinuteStep"
        }
    }

    public var message: String {
        switch self {
        case .invalidMin(let value): return "Konfigurasjonsfeil: min «\(value)» har feil format."
        case .invalidMax(let value): return "Konfigurasjonsfeil: max «\(value)» har feil format."
        case .minGreaterThanMax(let min, let max): return "Konfigurasjonsfeil: min «\(min)» er etter max «\(max)»."
        case .invalidMinuteStep(let step): return "Konfigurasjonsfeil: minuteStep \(step) må være et positivt tall som går opp i 60."
        }
    }
}

/// Why a candidate value cannot be confirmed. Never rounded or corrected.
public enum SkeletonTemporalValidationError: Error, Equatable, Sendable {
    case configuration([SkeletonTemporalConfigurationError])
    case emptyNotAllowed
    case invalidFormat(String)
    case belowMin(value: String, min: String)
    case aboveMax(value: String, max: String)
    case offStep(value: String, minuteStep: Int)

    public var code: String {
        switch self {
        case .configuration: return "configuration"
        case .emptyNotAllowed: return "emptyNotAllowed"
        case .invalidFormat: return "invalidFormat"
        case .belowMin: return "belowMin"
        case .aboveMax: return "aboveMax"
        case .offStep: return "offStep"
        }
    }

    public var message: String {
        switch self {
        case .configuration(let errors): return errors.map(\.message).joined(separator: " ")
        case .emptyNotAllowed: return "Feltet kan ikke være tomt."
        case .invalidFormat(let value): return "«\(value)» er ikke en gyldig verdi."
        case .belowMin(let value, let min): return "«\(value)» er før tidligste tillatte verdi «\(min)»."
        case .aboveMax(let value, let max): return "«\(value)» er etter seneste tillatte verdi «\(max)»."
        case .offStep(let value, let step): return "«\(value)» passer ikke med steg på \(step) minutter fra hel time."
        }
    }
}

/// What the renderer shows for the value read from `keypath`.
public enum SkeletonTemporalSourceState: Equatable {
    /// No value has been read yet (missing key or not loaded). Not the same as empty.
    case notLoaded
    /// The source holds JSON null: confirmed empty.
    case empty
    /// A valid contract string.
    case valid(String)
    /// The source holds something that is not a valid value for this element.
    /// It is shown as invalid and never changed by the renderer.
    case invalid(raw: ValueType, reason: SkeletonTemporalValidationError)

    public var code: String {
        switch self {
        case .notLoaded: return "notLoaded"
        case .empty: return "empty"
        case .valid: return "valid"
        case .invalid: return "invalid"
        }
    }
}

/// The single write a confirm produces.
public struct SkeletonTemporalConfirmation: Equatable {
    public let targetKeypath: String
    /// `.string(contract value)` or `.null`.
    public let payload: ValueType
}

// MARK: - Shared rules

public enum SkeletonTemporalKind: String, Sendable {
    case time
    case date
}

/// The rules shared by TimeInput and DateInput. Pure, synchronous, platform independent.
public enum SkeletonTemporalRules {
    static func normalizedTime(_ text: String) -> String? { SkeletonLocalTime.parse(text)?.contractString }
    static func normalizedDate(_ text: String) -> String? { SkeletonLocalDate.parse(text)?.contractString }

    public static func configurationErrors(
        kind: SkeletonTemporalKind,
        min: String?,
        max: String?,
        minuteStep: Int?
    ) -> [SkeletonTemporalConfigurationError] {
        var errors: [SkeletonTemporalConfigurationError] = []
        let parse: (String) -> Bool = { text in
            kind == .time ? SkeletonLocalTime.parse(text) != nil : SkeletonLocalDate.parse(text) != nil
        }
        var minValid = false
        var maxValid = false
        if let min {
            if parse(min) { minValid = true } else { errors.append(.invalidMin(min)) }
        }
        if let max {
            if parse(max) { maxValid = true } else { errors.append(.invalidMax(max)) }
        }
        if minValid, maxValid, let min, let max, compare(kind: kind, min, max) == .orderedDescending {
            errors.append(.minGreaterThanMax(min: min, max: max))
        }
        if kind == .time, let minuteStep, (minuteStep <= 0 || 60 % minuteStep != 0) {
            errors.append(.invalidMinuteStep(minuteStep))
        }
        return errors
    }

    /// Both strings must already be valid contract values of `kind`.
    static func compare(kind: SkeletonTemporalKind, _ lhs: String, _ rhs: String) -> ComparisonResult {
        switch kind {
        case .time:
            guard let a = SkeletonLocalTime.parse(lhs), let b = SkeletonLocalTime.parse(rhs) else { return .orderedSame }
            return a == b ? .orderedSame : (a < b ? .orderedAscending : .orderedDescending)
        case .date:
            guard let a = SkeletonLocalDate.parse(lhs), let b = SkeletonLocalDate.parse(rhs) else { return .orderedSame }
            return a == b ? .orderedSame : (a < b ? .orderedAscending : .orderedDescending)
        }
    }

    /// Validates a candidate value without considering configuration or emptiness.
    static func validateValue(
        kind: SkeletonTemporalKind,
        _ candidate: String,
        min: String?,
        max: String?,
        minuteStep: Int
    ) -> Result<String, SkeletonTemporalValidationError> {
        let parsed: String?
        switch kind {
        case .time: parsed = normalizedTime(candidate)
        case .date: parsed = normalizedDate(candidate)
        }
        guard let value = parsed, value == candidate else {
            return .failure(.invalidFormat(candidate))
        }
        if let min, compare(kind: kind, value, min) == .orderedAscending {
            return .failure(.belowMin(value: value, min: min))
        }
        if let max, compare(kind: kind, value, max) == .orderedDescending {
            return .failure(.aboveMax(value: value, max: max))
        }
        if kind == .time, minuteStep > 1, let time = SkeletonLocalTime.parse(value), time.minute % minuteStep != 0 {
            return .failure(.offStep(value: value, minuteStep: minuteStep))
        }
        return .success(value)
    }

    /// The confirm rule. `candidate == nil` means the user asked to clear the field.
    static func confirm(
        kind: SkeletonTemporalKind,
        candidate: String?,
        min: String?,
        max: String?,
        minuteStep: Int,
        allowsEmpty: Bool,
        configurationErrors: [SkeletonTemporalConfigurationError],
        targetKeypath: String
    ) -> Result<SkeletonTemporalConfirmation, SkeletonTemporalValidationError> {
        guard configurationErrors.isEmpty else { return .failure(.configuration(configurationErrors)) }
        guard let candidate else {
            return allowsEmpty
                ? .success(SkeletonTemporalConfirmation(targetKeypath: targetKeypath, payload: .null))
                : .failure(.emptyNotAllowed)
        }
        switch validateValue(kind: kind, candidate, min: min, max: max, minuteStep: minuteStep) {
        case .success(let value):
            return .success(SkeletonTemporalConfirmation(targetKeypath: targetKeypath, payload: .string(value)))
        case .failure(let error):
            return .failure(error)
        }
    }

    /// `source == nil` means the key is missing or not loaded yet.
    static func sourceState(
        kind: SkeletonTemporalKind,
        source: ValueType?,
        min: String?,
        max: String?,
        minuteStep: Int,
        allowsEmpty: Bool
    ) -> SkeletonTemporalSourceState {
        guard let source else { return .notLoaded }
        switch source {
        case .null:
            // Empty is a state, not an error, also when allowsEmpty is false:
            // the user must then pick a value; clearing stays refused.
            return .empty
        case .string(let text):
            switch validateValue(kind: kind, text, min: min, max: max, minuteStep: minuteStep) {
            case .success(let value): return .valid(value)
            case .failure(let error): return .invalid(raw: source, reason: error)
            }
        default:
            return .invalid(raw: source, reason: .invalidFormat((try? source.jsonString()) ?? "\(source)"))
        }
    }
}

// MARK: - TimeInput

public struct SkeletonTimeInput: Codable, Identifiable {
    public var id = UUID()
    public var label: String?
    /// Reads the current value ("HH:mm" or null).
    public var keypath: String
    /// Where confirm writes. Defaults to `keypath`.
    public var actionKeypath: String?
    public var min: String?
    public var max: String?
    public var allowsEmpty: Bool?
    public var minuteStep: Int?
    public var modifiers: SkeletonModifiers?

    public static let defaultMinuteStep = 1

    public init(
        id: UUID = UUID(),
        label: String? = nil,
        keypath: String,
        actionKeypath: String? = nil,
        min: String? = nil,
        max: String? = nil,
        allowsEmpty: Bool? = nil,
        minuteStep: Int? = nil,
        modifiers: SkeletonModifiers? = nil
    ) {
        self.id = id
        self.label = label
        self.keypath = keypath
        self.actionKeypath = actionKeypath
        self.min = min
        self.max = max
        self.allowsEmpty = allowsEmpty
        self.minuteStep = minuteStep
        self.modifiers = modifiers
    }

    enum ElementKey: CodingKey { case TimeInput }
    enum CodingKeys: CodingKey {
        case id, label, keypath, actionKeypath, min, max, allowsEmpty, minuteStep, modifiers
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // An id that is not a UUID is ignored (unknown/invalid optional data is tolerated).
        if let decodedID = try? container.decodeIfPresent(UUID.self, forKey: .id) {
            self.id = decodedID
        }
        self.label = try container.decodeIfPresent(String.self, forKey: .label)
        self.keypath = try container.decode(String.self, forKey: .keypath)
        self.actionKeypath = try container.decodeIfPresent(String.self, forKey: .actionKeypath)
        self.min = try container.decodeIfPresent(String.self, forKey: .min)
        self.max = try container.decodeIfPresent(String.self, forKey: .max)
        self.allowsEmpty = try container.decodeIfPresent(Bool.self, forKey: .allowsEmpty)
        self.minuteStep = try container.decodeIfPresent(Int.self, forKey: .minuteStep)
        self.modifiers = try container.decodeIfPresent(SkeletonModifiers.self, forKey: .modifiers)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: ElementKey.self)
        var element = container.nestedContainer(keyedBy: CodingKeys.self, forKey: .TimeInput)
        try element.encode(id, forKey: .id)
        try element.encodeIfPresent(label, forKey: .label)
        try element.encode(keypath, forKey: .keypath)
        try element.encodeIfPresent(actionKeypath, forKey: .actionKeypath)
        try element.encodeIfPresent(min, forKey: .min)
        try element.encodeIfPresent(max, forKey: .max)
        try element.encodeIfPresent(allowsEmpty, forKey: .allowsEmpty)
        try element.encodeIfPresent(minuteStep, forKey: .minuteStep)
        try element.encodeIfPresent(modifiers, forKey: .modifiers)
    }

    public var effectiveAllowsEmpty: Bool { allowsEmpty ?? false }
    public var effectiveMinuteStep: Int { minuteStep ?? Self.defaultMinuteStep }
    public var confirmTargetKeypath: String { actionKeypath ?? keypath }

    public var configurationErrors: [SkeletonTemporalConfigurationError] {
        SkeletonTemporalRules.configurationErrors(kind: .time, min: min, max: max, minuteStep: minuteStep)
    }

    /// The single write for a confirm, or why confirm is refused. `nil` = clear.
    public func confirm(_ candidate: String?) -> Result<SkeletonTemporalConfirmation, SkeletonTemporalValidationError> {
        SkeletonTemporalRules.confirm(
            kind: .time, candidate: candidate, min: min, max: max,
            minuteStep: effectiveMinuteStep, allowsEmpty: effectiveAllowsEmpty,
            configurationErrors: configurationErrors, targetKeypath: confirmTargetKeypath
        )
    }

    /// `source == nil` means not loaded / missing key.
    public func sourceState(_ source: ValueType?) -> SkeletonTemporalSourceState {
        SkeletonTemporalRules.sourceState(
            kind: .time, source: source, min: min, max: max,
            minuteStep: effectiveMinuteStep, allowsEmpty: effectiveAllowsEmpty
        )
    }
}

// MARK: - DateInput

public struct SkeletonDateInput: Codable, Identifiable {
    public var id = UUID()
    public var label: String?
    /// Reads the current value ("yyyy-MM-dd" or null).
    public var keypath: String
    /// Where confirm writes. Defaults to `keypath`.
    public var actionKeypath: String?
    public var min: String?
    public var max: String?
    public var allowsEmpty: Bool?
    public var modifiers: SkeletonModifiers?

    public init(
        id: UUID = UUID(),
        label: String? = nil,
        keypath: String,
        actionKeypath: String? = nil,
        min: String? = nil,
        max: String? = nil,
        allowsEmpty: Bool? = nil,
        modifiers: SkeletonModifiers? = nil
    ) {
        self.id = id
        self.label = label
        self.keypath = keypath
        self.actionKeypath = actionKeypath
        self.min = min
        self.max = max
        self.allowsEmpty = allowsEmpty
        self.modifiers = modifiers
    }

    enum ElementKey: CodingKey { case DateInput }
    enum CodingKeys: CodingKey {
        case id, label, keypath, actionKeypath, min, max, allowsEmpty, modifiers
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let decodedID = try? container.decodeIfPresent(UUID.self, forKey: .id) {
            self.id = decodedID
        }
        self.label = try container.decodeIfPresent(String.self, forKey: .label)
        self.keypath = try container.decode(String.self, forKey: .keypath)
        self.actionKeypath = try container.decodeIfPresent(String.self, forKey: .actionKeypath)
        self.min = try container.decodeIfPresent(String.self, forKey: .min)
        self.max = try container.decodeIfPresent(String.self, forKey: .max)
        self.allowsEmpty = try container.decodeIfPresent(Bool.self, forKey: .allowsEmpty)
        self.modifiers = try container.decodeIfPresent(SkeletonModifiers.self, forKey: .modifiers)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: ElementKey.self)
        var element = container.nestedContainer(keyedBy: CodingKeys.self, forKey: .DateInput)
        try element.encode(id, forKey: .id)
        try element.encodeIfPresent(label, forKey: .label)
        try element.encode(keypath, forKey: .keypath)
        try element.encodeIfPresent(actionKeypath, forKey: .actionKeypath)
        try element.encodeIfPresent(min, forKey: .min)
        try element.encodeIfPresent(max, forKey: .max)
        try element.encodeIfPresent(allowsEmpty, forKey: .allowsEmpty)
        try element.encodeIfPresent(modifiers, forKey: .modifiers)
    }

    public var effectiveAllowsEmpty: Bool { allowsEmpty ?? false }
    public var confirmTargetKeypath: String { actionKeypath ?? keypath }

    public var configurationErrors: [SkeletonTemporalConfigurationError] {
        SkeletonTemporalRules.configurationErrors(kind: .date, min: min, max: max, minuteStep: nil)
    }

    public func confirm(_ candidate: String?) -> Result<SkeletonTemporalConfirmation, SkeletonTemporalValidationError> {
        SkeletonTemporalRules.confirm(
            kind: .date, candidate: candidate, min: min, max: max,
            minuteStep: 1, allowsEmpty: effectiveAllowsEmpty,
            configurationErrors: configurationErrors, targetKeypath: confirmTargetKeypath
        )
    }

    public func sourceState(_ source: ValueType?) -> SkeletonTemporalSourceState {
        SkeletonTemporalRules.sourceState(
            kind: .date, source: source, min: min, max: max,
            minuteStep: 1, allowsEmpty: effectiveAllowsEmpty
        )
    }
}
