// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

//
//  SkeletonProgress.swift
//  CellBase
//
//  skeleton-spec/1.3-utkast, avsnitt 16: Visualization `kind: "progress"`.
//  Rendereren viser framdriften cellen rapporterer og avleder aldri status selv.
//  At et mål er nådd, avgjøres av cellen (et reaktivt mønster), ikke av 100 %.
//

import Foundation

public struct SkeletonProgressStep: Equatable {
    public var label: String
    public var state: String
}

public enum SkeletonProgressState: Equatable {
    case notLoaded
    case invalid(diagnostics: [String])
    case ready(SkeletonProgressReport)

    public var code: String {
        switch self {
        case .notLoaded: return "notLoaded"
        case .invalid: return "invalid"
        case .ready: return "ready"
        }
    }
}

public struct SkeletonProgressReport: Equatable {
    public var fraction: Double?
    public var percent: Int?
    public var status: String
    public var label: String?
    public var statusText: String?
    public var steps: [SkeletonProgressStep]
    public var diagnostics: [String]
}

public enum SkeletonProgress {
    public static let kind = "progress"
    public static let statuses: Set<String> = ["unknown", "inProgress", "reached", "blocked", "waiting"]
    public static let stepStates: Set<String> = ["done", "active", "pending", "blocked", "waiting"]

    private static func number(_ value: ValueType) -> Double? {
        switch value {
        case .integer(let v): return Double(v)
        case .number(let v): return Double(v)
        case .float(let v): return v.isFinite ? v : nil
        default: return nil
        }
    }

    private static func string(_ value: ValueType?) -> String? {
        if case .string(let s)? = value { return s }
        return nil
    }

    /// 16.2. `source` nil betyr ikke lastet (2.4a).
    public static func state(_ source: ValueType?) -> SkeletonProgressState {
        guard let source else { return .notLoaded }
        var object: Object
        if let value = number(source) {
            object = ["value": .float(value)]
        } else if case .object(let dictionary) = source {
            object = dictionary
        } else {
            return .invalid(diagnostics: ["invalidSource"])
        }

        var diagnostics: [String] = []
        var stepDiagnostics: [String] = []
        var fraction: Double?
        if let raw = object["value"], raw != .null {
            if let value = number(raw) {
                let clamped = min(1, max(0, value))
                if clamped != value { diagnostics.append("valueClamped") }
                fraction = clamped
            } else {
                diagnostics.insert("invalidValue", at: 0)
            }
        }

        var status = "unknown"
        if let raw = object["status"] {
            if let value = string(raw), statuses.contains(value) { status = value } else { diagnostics.append("unknownStatus") }
        }

        var steps: [SkeletonProgressStep] = []
        if case .list(let list)? = object["steps"] {
            for entry in list {
                guard case .object(let step) = entry, let label = string(step["label"]) else {
                    stepDiagnostics.append("invalidStep")
                    continue
                }
                var state = "pending"
                if let raw = step["state"] {
                    if let value = string(raw), stepStates.contains(value) { state = value } else { stepDiagnostics.append("unknownStepState") }
                }
                steps.append(SkeletonProgressStep(label: label, state: state))
            }
        }
        if fraction == nil, steps.isEmpty == false {
            fraction = Double(steps.filter { $0.state == "done" }.count) / Double(steps.count)
        }
        let percent = fraction.map { Int(($0 * 100 + 0.5 + 1e-9).rounded(.down)) }
        return .ready(SkeletonProgressReport(
            fraction: fraction,
            percent: percent,
            status: status,
            label: string(object["label"]),
            statusText: string(object["statusText"]),
            steps: steps,
            diagnostics: diagnostics + stepDiagnostics
        ))
    }

    /// Kilden for en `Visualization`: verdien på `keypath`, ellers `spec`.
    public static func source(for visualization: SkeletonVisualization, read: (String) -> ValueType?) -> ValueType? {
        if let keypath = SkeletonDataBinding.normalized(visualization.keypath) { return read(keypath) }
        return visualization.spec
    }

    /// 16.3: statusmerket i tekst.
    public static func statusLabel(_ status: String) -> String {
        switch status {
        case "inProgress": return "I gang"
        case "reached": return "Nådd"
        case "blocked": return "Blokkert"
        case "waiting": return "Venter"
        default: return "Ukjent"
        }
    }

    public static func stepStateLabel(_ state: String) -> String {
        switch state {
        case "done": return "Ferdig"
        case "active": return "I gang"
        case "blocked": return "Blokkert"
        case "waiting": return "Venter"
        default: return "Ikke startet"
        }
    }
}
