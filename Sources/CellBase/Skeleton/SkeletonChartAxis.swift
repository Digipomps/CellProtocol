// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

// Fixed value axis for Visualization kind "chart": spec.yMin / spec.yMax.
// Normative contract: Docs/SkeletonSpec/SKELETON-SPEC.md (skeleton-spec/1.1-utkast),
// section "Visualization chart: fast verdiakse". Pure and platform independent;
// renderers draw what this returns and never re-derive the axis.

/// Where a value lies relative to the fixed axis.
public enum SkeletonChartAxisClip: String, Equatable, Sendable {
    /// Inside [yMin, yMax]. Fixture code "none".
    case inside = "none"
    /// Value > yMax. Drawn at the top edge with an up marker, "over aksen".
    case above
    /// Value < yMin. Drawn at the bottom edge with a down marker, "under aksen".
    case below
}

/// One value placed on the axis. `position` is in [0, 1] (0 = yMin, 1 = yMax).
/// `rawValue` is never altered: labels and action payloads use it.
public struct SkeletonChartAxisPlacement: Equatable, Sendable {
    public let rawValue: Double
    public let position: Double
    public let clip: SkeletonChartAxisClip
}

public enum SkeletonChartAxisDiagnostic: Equatable, Sendable {
    /// yMin/yMax present but not a finite JSON number. The field is treated as absent.
    case invalidBound(field: String)
    /// Both given and yMax <= yMin. Both are ignored; the chart uses automatic scaling.
    case invalidRange(yMin: Double, yMax: Double)
    /// One bound given; the computed side gave a span <= 0 and was moved one unit.
    case degenerateSpanAdjusted

    public var code: String {
        switch self {
        case .invalidBound: return "invalidBound"
        case .invalidRange: return "invalidRange"
        case .degenerateSpanAdjusted: return "degenerateSpanAdjusted"
        }
    }

    public var message: String {
        switch self {
        case .invalidBound(let field): return "spec.\(field) er ikke et endelig tall og ignoreres."
        case .invalidRange(let lo, let hi): return "spec.yMax (\(hi)) må være større enn spec.yMin (\(lo)); begge ignoreres."
        case .degenerateSpanAdjusted: return "Aksespennet ble null eller negativt og er utvidet med 1."
        }
    }
}

public struct SkeletonChartAxis: Equatable, Sendable {
    public enum Mode: String, Equatable, Sendable {
        /// No usable bounds. Renderers keep their existing automatic behaviour.
        case automatic
        /// A fixed axis from spec.yMin / spec.yMax (one or both given).
        case fixed
    }

    public let mode: Mode
    /// Set only in `.fixed`.
    public let yMin: Double?
    public let yMax: Double?
    public let diagnostics: [SkeletonChartAxisDiagnostic]

    /// Resolves the axis from a chart `spec` and its visible (non-suppressed) values.
    /// Suppressed buckets must be left out of `values`: they carry no number.
    public static func resolve(spec: ValueType?, values: [Double]) -> SkeletonChartAxis {
        var diagnostics: [SkeletonChartAxisDiagnostic] = []
        let object: Object?
        if case .object(let o)? = spec { object = o } else { object = nil }

        func bound(_ field: String) -> Double? {
            guard let raw = object?[field] else { return nil }
            if case .null = raw { return nil }
            guard let number = finiteNumber(raw) else {
                diagnostics.append(.invalidBound(field: field))
                return nil
            }
            return number
        }

        let givenMin = bound("yMin")
        let givenMax = bound("yMax")
        let finiteValues = values.filter { $0.isFinite }
        let dataMin = finiteValues.min() ?? 0
        let dataMax = finiteValues.max() ?? 0

        switch (givenMin, givenMax) {
        case (nil, nil):
            return SkeletonChartAxis(mode: .automatic, yMin: nil, yMax: nil, diagnostics: diagnostics)
        case let (lo?, hi?):
            guard hi > lo else {
                diagnostics.append(.invalidRange(yMin: lo, yMax: hi))
                return SkeletonChartAxis(mode: .automatic, yMin: nil, yMax: nil, diagnostics: diagnostics)
            }
            return SkeletonChartAxis(mode: .fixed, yMin: lo, yMax: hi, diagnostics: diagnostics)
        case let (lo?, nil):
            var hi = Swift.max(dataMax, lo)
            if hi - lo <= 0 {
                hi = lo + 1
                diagnostics.append(.degenerateSpanAdjusted)
            }
            return SkeletonChartAxis(mode: .fixed, yMin: lo, yMax: hi, diagnostics: diagnostics)
        case let (nil, hi?):
            var lo = Swift.min(0, dataMin)
            if hi - lo <= 0 {
                // The given bound is kept exactly; only the computed side moves.
                lo = hi - 1
                diagnostics.append(.degenerateSpanAdjusted)
            }
            return SkeletonChartAxis(mode: .fixed, yMin: lo, yMax: hi, diagnostics: diagnostics)
        }
    }

    public var isFixed: Bool { mode == .fixed }

    /// The bar baseline in value space: 0 when it lies in [yMin, yMax], else the nearest edge.
    public var baseline: Double? {
        guard let yMin, let yMax else { return nil }
        return Swift.min(Swift.max(0, yMin), yMax)
    }

    /// True when 0 is outside [yMin, yMax]: bars start at an edge, and the
    /// renderer must mark the axis as truncated.
    public var isTruncated: Bool {
        guard let yMin, let yMax else { return false }
        return 0 < yMin || 0 > yMax
    }

    /// Recommended axis labels (KAN in 1.1): yMin, 0 when strictly inside, yMax.
    public var recommendedTicks: [Double] {
        guard let yMin, let yMax else { return [] }
        var ticks = [yMin]
        if yMin < 0, 0 < yMax { ticks.append(0) }
        ticks.append(yMax)
        return ticks
    }

    /// Normalised position of `value`, clipped to [0, 1], with its clip side.
    public func place(_ value: Double) -> SkeletonChartAxisPlacement? {
        guard let yMin, let yMax, value.isFinite else { return nil }
        let raw = (value - yMin) / (yMax - yMin)
        if raw > 1 { return SkeletonChartAxisPlacement(rawValue: value, position: 1, clip: .above) }
        if raw < 0 { return SkeletonChartAxisPlacement(rawValue: value, position: 0, clip: .below) }
        return SkeletonChartAxisPlacement(rawValue: value, position: raw, clip: .inside)
    }

    /// Normalised position of the bar baseline.
    public var baselinePosition: Double? {
        guard let baseline, let placed = place(baseline) else { return nil }
        return placed.position
    }

    /// Minimum bar height as a fraction of the plot height (SKAL, also with a fixed axis).
    /// Renderers additionally keep at least one visible level (1 pt / 1 px).
    public static let minimumBarFraction = 0.02

    /// The drawn extent of a bar for `value`, in normalised units [0, 1].
    /// A value on the baseline gets zero height (a separate zero mark).
    /// Any other value gets at least `minimumBarFraction`, growing away from
    /// the baseline and clamped to the plot (a bar never crosses the baseline). The raw value and clip marker are unchanged.
    public func barExtent(_ value: Double) -> (bottom: Double, top: Double)? {
        guard let placed = place(value), let base = baselinePosition else { return nil }
        if placed.position == base { return (base, base) }
        let height = Swift.max(abs(placed.position - base), Self.minimumBarFraction)
        // The bar always starts at the baseline; only its far end moves.
        if placed.position > base { return (base, Swift.min(base + height, 1)) }
        return (Swift.max(base - height, 0), base)
    }

    static func finiteNumber(_ value: ValueType) -> Double? {
        let number: Double
        switch value {
        case .float(let v): number = v
        case .integer(let v): number = Double(v)
        case .number(let v): number = Double(v)
        default: return nil
        }
        return number.isFinite ? number : nil
    }
}
