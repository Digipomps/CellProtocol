// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

/// Narrows the Grants of an Agreement to declared purposes.
///
/// A `PurposeCondition` never grants anything. It only removes access that a
/// Grant would otherwise give: a use under a Contract that carries (or whose
/// cell template carries) a condition covering the keypath must declare one
/// purpose, and that purpose must be listed exactly. A missing purpose,
/// `purpose://prompt.unknown`, a malformed ref or a ref outside the list is
/// denied. Refs are names, not paths: a parent ref never implies a child and a
/// child never implies a parent (`haven.purpose-notation.v1`).
///
/// The owner path is not narrowed by this condition.
///
/// PDD: CellProtocolDocuments/Deliverables/PDD_formaalsbetingelse-i-agreement_2026-12-04.
public struct PurposeCondition: Codable, Condition, Equatable, Sendable {
    public static let unknownPurposeRef = "purpose://prompt.unknown"
    /// Field name a caller uses to declare the purpose of one use in a set payload.
    public static let declaredPurposeField = "purposeRef"

    public var uuid: String
    public var name: String
    /// Exact purpose refs this Agreement may be used for. Must be non-empty.
    public var allowedPurposeRefs: [String]
    /// Keypaths the condition covers. `nil` covers every Grant in the Agreement.
    /// A listed keypath covers itself and its children (`a` covers `a.b`).
    public var appliesToKeypaths: [String]?

    public init(
        allowedPurposeRefs: [String],
        appliesToKeypaths: [String]? = nil,
        name: String = "Purpose condition"
    ) {
        self.uuid = UUID().uuidString
        self.name = name
        self.allowedPurposeRefs = allowedPurposeRefs
        self.appliesToKeypaths = appliesToKeypaths
    }

    enum CodingKeys: String, CodingKey {
        case uuid
        case name
        case allowedPurposeRefs
        case appliesToKeypaths
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        uuid = try values.decodeIfPresent(String.self, forKey: .uuid) ?? UUID().uuidString
        name = try values.decodeIfPresent(String.self, forKey: .name) ?? "Purpose condition"
        allowedPurposeRefs = try values.decode([String].self, forKey: .allowedPurposeRefs)
        appliesToKeypaths = try values.decodeIfPresent([String].self, forKey: .appliesToKeypaths)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(uuid, forKey: .uuid)
        try container.encode(name, forKey: .name)
        try container.encode(allowedPurposeRefs.sorted(), forKey: .allowedPurposeRefs)
        try container.encodeIfPresent(appliesToKeypaths?.sorted(), forKey: .appliesToKeypaths)
    }

    // MARK: Validity

    /// A condition is valid when its list is non-empty, has no duplicates,
    /// every ref follows the shared notation and none is the unknown purpose.
    /// An invalid condition fails closed: admission is unmet and every covered
    /// use is denied.
    public var isValid: Bool {
        guard allowedPurposeRefs.isEmpty == false,
              Set(allowedPurposeRefs).count == allowedPurposeRefs.count,
              allowedPurposeRefs.allSatisfy({ PurposeRefSyntax.isValid($0) && $0 != Self.unknownPurposeRef }) else {
            return false
        }
        if let keypaths = appliesToKeypaths {
            guard keypaths.isEmpty == false,
                  Set(keypaths).count == keypaths.count,
                  keypaths.allSatisfy({ $0.isEmpty == false && $0.contains(" ") == false }) else {
                return false
            }
        }
        return true
    }

    public func applies(toKeypath keypath: String) -> Bool {
        guard let keypaths = appliesToKeypaths else { return true }
        return keypaths.contains { keypath == $0 || keypath.hasPrefix($0 + ".") }
    }

    /// True when `self` is a valid narrowing of `template`: same coverage and
    /// a non-empty subset of its purposes.
    public func narrows(_ template: PurposeCondition) -> Bool {
        isValid
            && template.isValid
            && Set(appliesToKeypaths ?? []) == Set(template.appliesToKeypaths ?? [])
            && (appliesToKeypaths == nil) == (template.appliesToKeypaths == nil)
            && Set(allowedPurposeRefs).isSubset(of: Set(template.allowedPurposeRefs))
    }

    // MARK: Condition

    /// At admission the condition only checks that it is well formed. The
    /// purpose of each use is checked when the Contract is used.
    public func isMet(context: ConnectContext) async -> ConditionState {
        isValid ? .met : .unmet
    }

    public func resolve(context: ConnectContext) async {}

    // MARK: Evaluation

    public func evaluate(declared: String?) -> PurposeEvaluation {
        guard isValid else { return .invalidCondition }
        return Self.evaluate(declared: declared, allowed: allowedPurposeRefs)
    }

    /// The one purpose rule. Cells that keep a purpose list outside an
    /// Agreement (for example in a signed credential or an endpoint policy)
    /// call this instead of writing their own check.
    public static func evaluate(declared: String?, allowed: [String]) -> PurposeEvaluation {
        guard let declared, declared.isEmpty == false else { return .missing }
        guard declared != unknownPurposeRef else { return .unknown }
        guard PurposeRefSyntax.isValid(declared) else { return .invalidRef }
        guard allowed.isEmpty == false,
              allowed.allSatisfy({ PurposeRefSyntax.isValid($0) && $0 != unknownPurposeRef }) else {
            return .invalidCondition
        }
        return allowed.contains(declared) ? .allowed : .notAllowed
    }

    /// Evaluates every condition that covers `keypath`. All of them must
    /// accept. No covering condition means the purpose is not narrowed.
    public static func evaluate(
        conditions: [PurposeCondition],
        keypath: String,
        declared: String?
    ) -> PurposeEvaluation {
        let covering = conditions.filter { $0.applies(toKeypath: keypath) }
        guard covering.isEmpty == false else { return .notNarrowed }
        for condition in covering {
            let result = condition.evaluate(declared: declared)
            if result != .allowed { return result }
        }
        return .allowed
    }

    /// Reads the declared purpose from a set payload (`{"purposeRef": "…"}`).
    public static func declaredPurpose(in value: ValueType?) -> String? {
        guard let value, case .object(let object) = value,
              case .string(let ref)? = object[declaredPurposeField] else {
            return nil
        }
        return ref
    }
}

public enum PurposeEvaluation: String, Codable, Sendable, Equatable {
    /// No condition covers the keypath; access is decided by Grants alone.
    case notNarrowed = "not_narrowed"
    case allowed
    case missing = "purpose_missing"
    case unknown = "purpose_unknown"
    case invalidRef = "purpose_invalid_ref"
    case notAllowed = "purpose_not_allowed"
    case invalidCondition = "purpose_condition_invalid"

    public var permits: Bool { self == .allowed || self == .notNarrowed }
    public var reasonCode: String { rawValue }
}

/// The purpose a caller declared for the current use. GeneralCell.set and the
/// resolver set it from the payload's `purposeRef`; a cell may set it
/// explicitly through `authorizationDecision(requestedAccess:at:for:purposeRef:)`.
public enum PurposeDeclaration {
    @TaskLocal public static var current: String?
}

public extension Agreement {
    var purposeConditions: [PurposeCondition] {
        conditions.compactMap { $0 as? PurposeCondition }
    }

    var nonPurposeConditions: [any Condition] {
        conditions.filter { ($0 is PurposeCondition) == false }
    }
}

/// Syntax of a purpose ref, from `Book/haven_purpose_notation_v1.json`
/// (`ref.pattern`, `ref.maxLength`, `ref.reservedFirstSegments`).
/// Replaced by `PurposeRefNotation` when the shared notation lands in CellBase.
enum PurposeRefSyntax {
    static let scheme = "purpose://"
    static let maxLength = 128
    static let reservedFirstSegments: Set<String> = [
        "candidate", "draft", "active", "retired", "unknown", "local", "tmp"
    ]

    static func isValid(_ ref: String) -> Bool {
        guard ref.count <= maxLength, ref.hasPrefix(scheme) else { return false }
        let name = ref.dropFirst(scheme.count)
        let segments = name.split(separator: ".", omittingEmptySubsequences: false)
        guard let first = segments.first, segments.allSatisfy(isValidSegment) else { return false }
        return reservedFirstSegments.contains(String(first)) == false
    }

    private static func isValidSegment(_ segment: Substring) -> Bool {
        let parts = segment.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.isEmpty == false else { return false }
        return parts.allSatisfy { part in
            part.isEmpty == false && part.unicodeScalars.allSatisfy { (97...122).contains($0.value) || (48...57).contains($0.value) }
        }
    }
}
