// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

// TimeInput and DateInput: typed scalar inputs with an explicit confirm step.
// Normative contract: Docs/SkeletonSpec/SKELETON-SPEC.md (skeleton-spec/1.1-utkast),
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

// MARK: - Civil time arithmetic (portable, no calendar library needed)

/// Days since 1970-01-01 for a proleptic Gregorian date (H. Hinnant's algorithm).
func skeletonDaysFromCivil(_ year: Int, _ month: Int, _ day: Int) -> Int {
    let y = month <= 2 ? year - 1 : year
    let era = (y >= 0 ? y : y - 399) / 400
    let yoe = y - era * 400
    let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
    return era * 146097 + doe - 719468
}

func skeletonCivilFromDays(_ days: Int) -> (year: Int, month: Int, day: Int) {
    let z = days + 719468
    let era = (z >= 0 ? z : z - 146096) / 146097
    let doe = z - era * 146097
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
    let mp = (5 * doy + 2) / 153
    let d = doy - (153 * mp + 2) / 5 + 1
    let m = mp < 10 ? mp + 3 : mp - 9
    return (yoe + era * 400 + (m <= 2 ? 1 : 0), m, d)
}

private func floorDiv(_ a: Int, _ b: Int) -> Int {
    let q = a / b
    return (a % b != 0 && (a < 0) != (b < 0)) ? q - 1 : q
}

/// An instant as whole seconds since 1970-01-01T00:00:00Z.
public enum SkeletonInstant {
    /// Strict RFC 3339 for these elements: `yyyy-MM-ddTHH:mm:ss` + `Z` or `±HH:MM`.
    /// Seconds must be `00`; no fraction. Returns epoch seconds.
    public static func parseRFC3339(_ text: String) -> Int? {
        let s = Array(text.unicodeScalars)
        guard s.count == 20 || s.count == 25, s[10] == "T", s[16] == ":" else { return nil }
        guard let date = SkeletonLocalDate.parse(String(String.UnicodeScalarView(s[0..<10]))),
              let time = SkeletonLocalTime.parse(String(String.UnicodeScalarView(s[11..<16]))),
              String(String.UnicodeScalarView(s[17..<19])) == "00" else { return nil }
        var offset = 0
        if s.count == 20 {
            guard s[19] == "Z" else { return nil }
        } else {
            guard s[19] == "+" || s[19] == "-",
                  let off = SkeletonLocalTime.parse(String(String.UnicodeScalarView(s[20..<25]))) else { return nil }
            offset = (off.hour * 3600 + off.minute * 60) * (s[19] == "-" ? -1 : 1)
        }
        let local = skeletonDaysFromCivil(date.year, date.month, date.day) * 86400 + time.minutesSinceMidnight * 60
        return local - offset
    }

    /// `yyyy-MM-ddTHH:mm:ssZ`.
    public static func formatUTC(_ seconds: Int) -> String {
        let days = floorDiv(seconds, 86400)
        let rest = seconds - days * 86400
        let c = skeletonCivilFromDays(days)
        return String(format: "%04d-%02d-%02dT%02d:%02d:%02dZ", c.year, c.month, c.day, rest / 3600, (rest % 3600) / 60, rest % 60)
    }

    static func offset(_ zone: TimeZone, at seconds: Int) -> Int {
        zone.secondsFromGMT(for: Date(timeIntervalSince1970: TimeInterval(seconds)))
    }

    /// Wall-clock date and time of an instant in `zone`.
    public static func local(_ seconds: Int, in zone: TimeZone) -> (date: SkeletonLocalDate, time: SkeletonLocalTime)? {
        let local = seconds + offset(zone, at: seconds)
        let days = floorDiv(local, 86400)
        let rest = local - days * 86400
        let c = skeletonCivilFromDays(days)
        guard let date = SkeletonLocalDate(year: c.year, month: c.month, day: c.day),
              let time = SkeletonLocalTime(hour: rest / 3600, minute: (rest % 3600) / 60) else { return nil }
        return (date, time)
    }

    /// Every instant whose wall clock in `zone` is `date` + `time`, earliest first.
    /// Empty: the time does not exist (spring-forward gap). Two: it is ambiguous (fall-back).
    public static func instants(date: SkeletonLocalDate, time: SkeletonLocalTime, in zone: TimeZone) -> [Int] {
        let local = skeletonDaysFromCivil(date.year, date.month, date.day) * 86400 + time.minutesSinceMidnight * 60
        let offsets = Set([offset(zone, at: local - 86400), offset(zone, at: local), offset(zone, at: local + 86400)])
        return offsets.map { local - $0 }.filter { offset(zone, at: $0) == local - $0 }.sorted()
    }

    /// Start of `date` in `zone`: 00:00, or the first existing minute of the day when midnight is skipped.
    public static func startOfDay(_ date: SkeletonLocalDate, in zone: TimeZone) -> Int? {
        for minute in 0..<(24 * 60) {
            let time = SkeletonLocalTime(hour: minute / 60, minute: minute % 60)!
            if let first = instants(date: date, time: time, in: zone).first { return first }
        }
        return nil
    }
}

// MARK: - Errors and states

/// A problem in the skeleton (or a bound value it points to). Confirm is blocked while any
/// exists, and the renderer shows it. Codes are the stable names used by conformance fixtures.
public enum SkeletonTemporalConfigurationError: Error, Equatable, Sendable {
    case invalidMin(String)
    case invalidMax(String)
    case invalidMinKeypathValue(String)
    case invalidMaxKeypathValue(String)
    case minGreaterThanMax(min: String, max: String)
    case invalidMinuteStep(Int)
    case invalidTimeZone(String)

    public var code: String {
        switch self {
        case .invalidMin: return "invalidMin"
        case .invalidMax: return "invalidMax"
        case .invalidMinKeypathValue: return "invalidMinKeypathValue"
        case .invalidMaxKeypathValue: return "invalidMaxKeypathValue"
        case .minGreaterThanMax: return "minGreaterThanMax"
        case .invalidMinuteStep: return "invalidMinuteStep"
        case .invalidTimeZone: return "invalidTimeZone"
        }
    }

    public var message: String {
        switch self {
        case .invalidMin(let value): return "Konfigurasjonsfeil: min «\(value)» har feil format."
        case .invalidMax(let value): return "Konfigurasjonsfeil: max «\(value)» har feil format."
        case .invalidMinKeypathValue(let value): return "Konfigurasjonsfeil: verdien fra minKeypath («\(value)») har feil format."
        case .invalidMaxKeypathValue(let value): return "Konfigurasjonsfeil: verdien fra maxKeypath («\(value)») har feil format."
        case .minGreaterThanMax(let min, let max): return "Konfigurasjonsfeil: min «\(min)» er etter max «\(max)»."
        case .invalidMinuteStep(let step): return "Konfigurasjonsfeil: minuteStep \(step) må være et positivt tall som går opp i 60."
        case .invalidTimeZone(let value): return "Konfigurasjonsfeil: timeZone «\(value)» må være «floating» eller «user»."
        }
    }
}

/// Why a candidate value cannot be confirmed. Never rounded or corrected.
public enum SkeletonTemporalValidationError: Error, Equatable, Sendable {
    case configuration([SkeletonTemporalConfigurationError])
    case boundsNotLoaded([String])
    case emptyNotAllowed
    case invalidFormat(String)
    case belowMin(value: String, min: String)
    case aboveMax(value: String, max: String)
    case offStep(value: String, minuteStep: Int)
    case nonexistentLocalTime(String)

    public var code: String {
        switch self {
        case .configuration: return "configuration"
        case .boundsNotLoaded: return "boundsNotLoaded"
        case .emptyNotAllowed: return "emptyNotAllowed"
        case .invalidFormat: return "invalidFormat"
        case .belowMin: return "belowMin"
        case .aboveMax: return "aboveMax"
        case .offStep: return "offStep"
        case .nonexistentLocalTime: return "nonexistentLocalTime"
        }
    }

    public var message: String {
        switch self {
        case .configuration(let errors): return errors.map(\.message).joined(separator: " ")
        case .boundsNotLoaded: return "Grensene er ikke lastet ennå. Prøv igjen om litt."
        case .emptyNotAllowed: return "Feltet kan ikke være tomt."
        case .invalidFormat(let value): return "«\(value)» er ikke en gyldig verdi."
        case .belowMin(let value, let min): return "«\(value)» er før tidligste tillatte verdi «\(min)»."
        case .aboveMax(let value, let max): return "«\(value)» er etter seneste tillatte verdi «\(max)»."
        case .offStep(let value, let step): return "«\(value)» passer ikke med steg på \(step) minutter fra hel time."
        case .nonexistentLocalTime(let value): return "«\(value)» finnes ikke den dagen (sommertid)."
        }
    }
}

/// Why a read of a keypath failed (skeleton-spec 1.2, 2.4a): the read was refused,
/// got no answer, or the connection was closed. Whatever the cause, a failed read is
/// *not loaded*: never empty, and never grounds for clearing (`sourceNotLoaded`).
public enum SkeletonSourceReadError: String, Equatable, CaseIterable {
    case denied
    case timeout
    case closed
}

/// What the renderer shows for the value read from `keypath`.
public enum SkeletonTemporalSourceState: Equatable {
    /// No value has been read yet (missing key or not loaded). Not the same as empty.
    case notLoaded
    /// The source holds JSON null: confirmed empty.
    case empty
    /// A valid value. `value` is the normalised contract value (floating: as stored;
    /// user: RFC 3339 in UTC); `local` is the wall-clock value shown and edited.
    case valid(String, local: String)
    /// Not a valid value for this element. Shown as invalid and never changed.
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

public enum SkeletonTemporalKind: String, Sendable {
    case time
    case date
}

public enum SkeletonTemporalTimeZoneMode: String, Sendable {
    /// Wall-clock value without zone: "HH:mm" / "yyyy-MM-dd". Default.
    case floating
    /// RFC 3339 instant. Shown and edited in the user's zone, sent in UTC (Z).
    case user
}

/// What the renderer knows at the moment of a check.
public struct SkeletonTemporalContext {
    /// Values read for minKeypath/maxKeypath. A missing key means "not loaded yet".
    public var values: [String: ValueType]
    /// The user's zone: the IANA zone from the user's profile when known, else the device zone.
    public var userTimeZone: TimeZone
    /// TimeInput with timeZone "user": the local date ("yyyy-MM-dd", user zone) the chosen
    /// time belongs to. Renderers pass the local date of the current value, or today.
    public var referenceDate: String?

    public init(values: [String: ValueType] = [:], userTimeZone: TimeZone = .current, referenceDate: String? = nil) {
        self.values = values
        self.userTimeZone = userTimeZone
        self.referenceDate = referenceDate
    }
}

// MARK: - Shared rules

/// All rules shared by TimeInput, DateInput and Picker kind "time"/"date".
/// Pure and synchronous, given a context.
public struct SkeletonTemporalRuleSet: Equatable {
    public let kind: SkeletonTemporalKind
    public let min: String?
    public let max: String?
    public let minKeypath: String?
    public let maxKeypath: String?
    public let rawMinuteStep: Int?
    public let allowsEmpty: Bool
    public let timeZone: String?
    public let targetKeypath: String

    public var minuteStep: Int { kind == .time ? (rawMinuteStep ?? 1) : 1 }
    public var mode: SkeletonTemporalTimeZoneMode? { SkeletonTemporalTimeZoneMode(rawValue: timeZone ?? "floating") }

    private func isValidLocal(_ text: String) -> Bool {
        kind == .time ? SkeletonLocalTime.parse(text) != nil : SkeletonLocalDate.parse(text) != nil
    }

    private func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        switch kind {
        case .time:
            guard let a = SkeletonLocalTime.parse(lhs), let b = SkeletonLocalTime.parse(rhs) else { return .orderedSame }
            return a == b ? .orderedSame : (a < b ? .orderedAscending : .orderedDescending)
        case .date:
            guard let a = SkeletonLocalDate.parse(lhs), let b = SkeletonLocalDate.parse(rhs) else { return .orderedSame }
            return a == b ? .orderedSame : (a < b ? .orderedAscending : .orderedDescending)
        }
    }

    struct Bounds {
        var min: String?
        var max: String?
        var notLoaded: [String] = []
        var errors: [SkeletonTemporalConfigurationError] = []
    }

    /// Effective bounds. A keypath bound that is loaded and valid wins over the literal one;
    /// null falls back to the literal; missing (not loaded) makes the bound unknown;
    /// anything else is a configuration error.
    func bounds(_ context: SkeletonTemporalContext) -> Bounds {
        var result = Bounds()
        func resolve(keypath: String?, literal: String?, invalid: (String) -> SkeletonTemporalConfigurationError) -> String? {
            let usableLiteral = literal.flatMap { isValidLocal($0) ? $0 : nil }
            guard let keypath else { return usableLiteral }
            guard let value = context.values[keypath] else {
                result.notLoaded.append(keypath)
                return nil
            }
            switch value {
            case .null:
                return usableLiteral
            case .string(let text) where isValidLocal(text):
                return text
            default:
                result.errors.append(invalid((try? value.jsonString()) ?? "\(value)"))
                return nil
            }
        }
        result.min = resolve(keypath: minKeypath, literal: min, invalid: SkeletonTemporalConfigurationError.invalidMinKeypathValue)
        result.max = resolve(keypath: maxKeypath, literal: max, invalid: SkeletonTemporalConfigurationError.invalidMaxKeypathValue)
        return result
    }

    /// Order: invalidMin, invalidMax, invalidMinKeypathValue, invalidMaxKeypathValue,
    /// minGreaterThanMax, invalidMinuteStep, invalidTimeZone.
    public func configurationErrors(_ context: SkeletonTemporalContext = SkeletonTemporalContext()) -> [SkeletonTemporalConfigurationError] {
        var errors: [SkeletonTemporalConfigurationError] = []
        if let min, !isValidLocal(min) { errors.append(.invalidMin(min)) }
        if let max, !isValidLocal(max) { errors.append(.invalidMax(max)) }
        let effective = bounds(context)
        errors += effective.errors
        if let lo = effective.min, let hi = effective.max, compare(lo, hi) == .orderedDescending {
            errors.append(.minGreaterThanMax(min: lo, max: hi))
        }
        if kind == .time, let step = rawMinuteStep, step <= 0 || 60 % step != 0 {
            errors.append(.invalidMinuteStep(step))
        }
        if mode == nil, let timeZone { errors.append(.invalidTimeZone(timeZone)) }
        return errors
    }

    /// Checks a wall-clock value against format, effective bounds and step.
    func validateLocal(_ candidate: String, bounds: Bounds) -> SkeletonTemporalValidationError? {
        guard isValidLocal(candidate) else { return .invalidFormat(candidate) }
        if let lo = bounds.min, compare(candidate, lo) == .orderedAscending { return .belowMin(value: candidate, min: lo) }
        if let hi = bounds.max, compare(candidate, hi) == .orderedDescending { return .aboveMax(value: candidate, max: hi) }
        if kind == .time, minuteStep > 1, let time = SkeletonLocalTime.parse(candidate), time.minute % minuteStep != 0 {
            return .offStep(value: candidate, minuteStep: minuteStep)
        }
        return nil
    }

    /// The confirm rule. `candidate` is the wall-clock value the user picked
    /// ("HH:mm" or "yyyy-MM-dd"); `nil` means clear.
    /// Order: configuration, boundsNotLoaded, emptyNotAllowed, invalidFormat, belowMin,
    /// aboveMax, offStep, nonexistentLocalTime.
    public func confirm(_ candidate: String?, context: SkeletonTemporalContext = SkeletonTemporalContext())
        -> Result<SkeletonTemporalConfirmation, SkeletonTemporalValidationError> {
        let errors = configurationErrors(context)
        guard errors.isEmpty else { return .failure(.configuration(errors)) }
        let effective = bounds(context)
        guard effective.notLoaded.isEmpty else { return .failure(.boundsNotLoaded(effective.notLoaded)) }
        guard let candidate else {
            return allowsEmpty
                ? .success(SkeletonTemporalConfirmation(targetKeypath: targetKeypath, payload: .null))
                : .failure(.emptyNotAllowed)
        }
        if let error = validateLocal(candidate, bounds: effective) { return .failure(error) }

        switch mode ?? .floating {
        case .floating:
            return .success(SkeletonTemporalConfirmation(targetKeypath: targetKeypath, payload: .string(candidate)))
        case .user:
            let zone = context.userTimeZone
            let instant: Int?
            switch kind {
            case .date:
                instant = SkeletonLocalDate.parse(candidate).flatMap { SkeletonInstant.startOfDay($0, in: zone) }
            case .time:
                let day = context.referenceDate.flatMap(SkeletonLocalDate.parse)
                    ?? SkeletonInstant.local(Int(Date().timeIntervalSince1970), in: zone)?.date
                guard let day, let time = SkeletonLocalTime.parse(candidate) else { return .failure(.invalidFormat(candidate)) }
                // An ambiguous wall time (fall-back) resolves to the earliest instant.
                instant = SkeletonInstant.instants(date: day, time: time, in: zone).first
                if instant == nil { return .failure(.nonexistentLocalTime("\(day.contractString) \(candidate)")) }
            }
            guard let instant else { return .failure(.invalidFormat(candidate)) }
            return .success(SkeletonTemporalConfirmation(targetKeypath: targetKeypath, payload: .string(SkeletonInstant.formatUTC(instant))))
        }
    }

    /// `source == nil` means not loaded / missing key. Bounds that are not loaded yet are
    /// not checked here; the value is checked against the bounds that are known.
    /// skeleton-spec 1.2, 2.4a: a failed read is not loaded, also when the runtime still
    /// holds a value from an earlier read. That value is not shown as current.
    public func sourceState(_ source: ValueType?, readError: SkeletonSourceReadError?, context: SkeletonTemporalContext = SkeletonTemporalContext()) -> SkeletonTemporalSourceState {
        if readError != nil { return .notLoaded }
        return sourceState(source, context: context)
    }

    public func sourceState(_ source: ValueType?, context: SkeletonTemporalContext = SkeletonTemporalContext()) -> SkeletonTemporalSourceState {
        guard let source else { return .notLoaded }
        guard case .string(let text) = source else {
            if case .null = source { return .empty }
            return .invalid(raw: source, reason: .invalidFormat((try? source.jsonString()) ?? "\(source)"))
        }
        let effective = bounds(context)
        switch mode ?? .floating {
        case .floating:
            if let error = validateLocal(text, bounds: effective) { return .invalid(raw: source, reason: error) }
            return .valid(text, local: text)
        case .user:
            guard let instant = SkeletonInstant.parseRFC3339(text),
                  let local = SkeletonInstant.local(instant, in: context.userTimeZone) else {
                return .invalid(raw: source, reason: .invalidFormat(text))
            }
            let wall = kind == .time ? local.time.contractString : local.date.contractString
            if let error = validateLocal(wall, bounds: effective) { return .invalid(raw: source, reason: error) }
            return .valid(SkeletonInstant.formatUTC(instant), local: wall)
        }
    }
}

// MARK: - TimeInput

public struct SkeletonTimeInput: Codable, Identifiable {
    public var id = UUID()
    public var label: String?
    /// Reads the current value.
    public var keypath: String
    /// Where confirm writes. Defaults to `keypath`.
    public var actionKeypath: String?
    public var min: String?
    public var max: String?
    public var minKeypath: String?
    public var maxKeypath: String?
    public var allowsEmpty: Bool?
    public var minuteStep: Int?
    /// "floating" (default) or "user".
    public var timeZone: String?
    public var modifiers: SkeletonModifiers?

    public static let defaultMinuteStep = 1

    public init(
        id: UUID = UUID(),
        label: String? = nil,
        keypath: String,
        actionKeypath: String? = nil,
        min: String? = nil,
        max: String? = nil,
        minKeypath: String? = nil,
        maxKeypath: String? = nil,
        allowsEmpty: Bool? = nil,
        minuteStep: Int? = nil,
        timeZone: String? = nil,
        modifiers: SkeletonModifiers? = nil
    ) {
        self.id = id
        self.label = label
        self.keypath = keypath
        self.actionKeypath = actionKeypath
        self.min = min
        self.max = max
        self.minKeypath = minKeypath
        self.maxKeypath = maxKeypath
        self.allowsEmpty = allowsEmpty
        self.minuteStep = minuteStep
        self.timeZone = timeZone
        self.modifiers = modifiers
    }

    enum ElementKey: CodingKey { case TimeInput }
    enum CodingKeys: CodingKey {
        case id, label, keypath, actionKeypath, min, max, minKeypath, maxKeypath, allowsEmpty, minuteStep, timeZone, modifiers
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
        self.minKeypath = try container.decodeIfPresent(String.self, forKey: .minKeypath)
        self.maxKeypath = try container.decodeIfPresent(String.self, forKey: .maxKeypath)
        self.allowsEmpty = try container.decodeIfPresent(Bool.self, forKey: .allowsEmpty)
        self.minuteStep = try container.decodeIfPresent(Int.self, forKey: .minuteStep)
        self.timeZone = try container.decodeIfPresent(String.self, forKey: .timeZone)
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
        try element.encodeIfPresent(minKeypath, forKey: .minKeypath)
        try element.encodeIfPresent(maxKeypath, forKey: .maxKeypath)
        try element.encodeIfPresent(allowsEmpty, forKey: .allowsEmpty)
        try element.encodeIfPresent(minuteStep, forKey: .minuteStep)
        try element.encodeIfPresent(timeZone, forKey: .timeZone)
        try element.encodeIfPresent(modifiers, forKey: .modifiers)
    }

    public var effectiveAllowsEmpty: Bool { allowsEmpty ?? false }
    public var effectiveMinuteStep: Int { minuteStep ?? Self.defaultMinuteStep }
    public var confirmTargetKeypath: String { actionKeypath ?? keypath }

    public var rules: SkeletonTemporalRuleSet {
        SkeletonTemporalRuleSet(kind: .time, min: min, max: max, minKeypath: minKeypath, maxKeypath: maxKeypath,
                                rawMinuteStep: minuteStep, allowsEmpty: effectiveAllowsEmpty, timeZone: timeZone,
                                targetKeypath: confirmTargetKeypath)
    }

    /// Configuration errors with no bound values loaded (keypath bounds unknown, not errors).
    public var configurationErrors: [SkeletonTemporalConfigurationError] { rules.configurationErrors() }

    public func confirm(_ candidate: String?, context: SkeletonTemporalContext = SkeletonTemporalContext())
        -> Result<SkeletonTemporalConfirmation, SkeletonTemporalValidationError> {
        rules.confirm(candidate, context: context)
    }

    public func sourceState(_ source: ValueType?, context: SkeletonTemporalContext = SkeletonTemporalContext()) -> SkeletonTemporalSourceState {
        rules.sourceState(source, context: context)
    }

    public func sourceState(_ source: ValueType?, readError: SkeletonSourceReadError?, context: SkeletonTemporalContext = SkeletonTemporalContext()) -> SkeletonTemporalSourceState {
        rules.sourceState(source, readError: readError, context: context)
    }
}

// MARK: - DateInput

public struct SkeletonDateInput: Codable, Identifiable {
    public var id = UUID()
    public var label: String?
    public var keypath: String
    public var actionKeypath: String?
    public var min: String?
    public var max: String?
    public var minKeypath: String?
    public var maxKeypath: String?
    public var allowsEmpty: Bool?
    /// "floating" (default) or "user".
    public var timeZone: String?
    public var modifiers: SkeletonModifiers?

    public init(
        id: UUID = UUID(),
        label: String? = nil,
        keypath: String,
        actionKeypath: String? = nil,
        min: String? = nil,
        max: String? = nil,
        minKeypath: String? = nil,
        maxKeypath: String? = nil,
        allowsEmpty: Bool? = nil,
        timeZone: String? = nil,
        modifiers: SkeletonModifiers? = nil
    ) {
        self.id = id
        self.label = label
        self.keypath = keypath
        self.actionKeypath = actionKeypath
        self.min = min
        self.max = max
        self.minKeypath = minKeypath
        self.maxKeypath = maxKeypath
        self.allowsEmpty = allowsEmpty
        self.timeZone = timeZone
        self.modifiers = modifiers
    }

    enum ElementKey: CodingKey { case DateInput }
    enum CodingKeys: CodingKey {
        case id, label, keypath, actionKeypath, min, max, minKeypath, maxKeypath, allowsEmpty, timeZone, modifiers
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
        self.minKeypath = try container.decodeIfPresent(String.self, forKey: .minKeypath)
        self.maxKeypath = try container.decodeIfPresent(String.self, forKey: .maxKeypath)
        self.allowsEmpty = try container.decodeIfPresent(Bool.self, forKey: .allowsEmpty)
        self.timeZone = try container.decodeIfPresent(String.self, forKey: .timeZone)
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
        try element.encodeIfPresent(minKeypath, forKey: .minKeypath)
        try element.encodeIfPresent(maxKeypath, forKey: .maxKeypath)
        try element.encodeIfPresent(allowsEmpty, forKey: .allowsEmpty)
        try element.encodeIfPresent(timeZone, forKey: .timeZone)
        try element.encodeIfPresent(modifiers, forKey: .modifiers)
    }

    public var effectiveAllowsEmpty: Bool { allowsEmpty ?? false }
    public var confirmTargetKeypath: String { actionKeypath ?? keypath }

    public var rules: SkeletonTemporalRuleSet {
        SkeletonTemporalRuleSet(kind: .date, min: min, max: max, minKeypath: minKeypath, maxKeypath: maxKeypath,
                                rawMinuteStep: nil, allowsEmpty: effectiveAllowsEmpty, timeZone: timeZone,
                                targetKeypath: confirmTargetKeypath)
    }

    public var configurationErrors: [SkeletonTemporalConfigurationError] { rules.configurationErrors() }

    public func confirm(_ candidate: String?, context: SkeletonTemporalContext = SkeletonTemporalContext())
        -> Result<SkeletonTemporalConfirmation, SkeletonTemporalValidationError> {
        rules.confirm(candidate, context: context)
    }

    public func sourceState(_ source: ValueType?, context: SkeletonTemporalContext = SkeletonTemporalContext()) -> SkeletonTemporalSourceState {
        rules.sourceState(source, context: context)
    }

    public func sourceState(_ source: ValueType?, readError: SkeletonSourceReadError?, context: SkeletonTemporalContext = SkeletonTemporalContext()) -> SkeletonTemporalSourceState {
        rules.sourceState(source, readError: readError, context: context)
    }
}

// MARK: - Picker kind "time" / "date"

/// Picker with `kind` is decoded as the canonical TimeInput/DateInput (same fields and rules;
/// the value is read from Picker's `keypath`). Without `kind`, Picker keeps its list behaviour.
enum SkeletonPickerKind {
    struct Probe: Decodable { let kind: ValueType? }
}
