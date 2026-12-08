import Foundation

/// One way of writing a purpose reference, and one normalisation of the old forms.
///
/// The rule is `Book/haven_purpose_notation_v1.json` in CellProtocolDocuments. The values below are a copy
/// of that rule; `PurposeRefNotationTests` fails when the copy and the rule disagree, and runs the shared
/// conformance fixtures (`haven_purpose_notation_v1.fixtures.json`) that the Python reference
/// (`Tools/PurposePackages/purpose_notation.py`) also runs.
///
/// A purpose ref names a purpose. It never grants a right, and normalisation never guesses: every input
/// becomes one canonical ref or a `PurposeRefNotationError` with a stable `code`.
public struct PurposeRefNotation {
    public static let scheme = "purpose://"
    public static let maxLength = 128
    public static let rootRef = "purpose://root"
    public static let reservedFirstSegments: Set<String> = [
        "candidate", "draft", "active", "retired", "unknown", "local", "tmp"
    ]
    public static let specialRefs: Set<String> = ["purpose://root", "purpose://prompt.unknown"]
    /// Broadest first. A node may not have a broader scope than its parent.
    public static let scopeValues: [String] = ["commons", "protocol", "service", "domain", "scaffold", "personal"]
    /// Scopes that require `scopeName`, with the allowed names. Scopes not listed must not have one.
    public static let scopeNames: [String: Set<String>] = [
        "service": ["correspondence", "copilot", "gui", "data"],
        "domain": ["palazzo", "conference", "publishing"],
        "scaffold": ["digipomps-workbench"],
        "personal": ["family-learning"]
    ]
    public static let statusValues: Set<String> = ["candidate", "draft", "active", "retired"]

    // MARK: - Syntax

    /// `nil` when `ref` has the canonical form, otherwise the reason.
    public static func checkSyntax(_ ref: String) -> PurposeRefNotationError? {
        guard ref.hasPrefix(scheme) else { return .init(.notAPurposeRef, ref) }
        // Length is counted in Unicode scalars, as the rule file says (`ref.maxLengthUnit`).
        guard ref.unicodeScalars.count <= maxLength else { return .init(.tooLong, ref) }
        let name = ref.dropFirst(scheme.count)
        let segments = name.split(separator: ".", omittingEmptySubsequences: false)
        guard let first = segments.first, segments.allSatisfy(isValidSegment) else {
            return .init(.badSyntax, ref, hint: suggestion(for: ref))
        }
        if reservedFirstSegments.contains(String(first)) && specialRefs.contains(ref) == false {
            return .init(.reservedFirstSegment, ref)
        }
        return nil
    }

    public static func isValid(_ ref: String) -> Bool { checkSyntax(ref) == nil }

    private static func isValidSegment(_ segment: Substring) -> Bool {
        let parts = segment.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.isEmpty == false else { return false }
        return parts.allSatisfy { part in
            part.isEmpty == false && part.unicodeScalars.allSatisfy { (97...122).contains($0.value) || (48...57).contains($0.value) }
        }
    }

    private static func suggestion(for ref: String) -> String {
        var out = ""
        var lastWasDash = false
        for scalar in ref.dropFirst(scheme.count).lowercased().unicodeScalars {
            let keep = (97...122).contains(scalar.value) || (48...57).contains(scalar.value) || scalar == "." || scalar == "-"
            if keep { out.unicodeScalars.append(scalar); lastWasDash = scalar == "-" }
            else if lastWasDash == false { out.append("-"); lastWasDash = true }
        }
        return scheme + out.trimmingCharacters(in: CharacterSet(charactersIn: "-."))
    }

    // MARK: - Registry

    public struct Node: Codable, Equatable {
        public var purposeRef: String
        public var parentRef: String?
        public var scope: String?
        public var scopeName: String?
        public var status: String?
        public var title: String?
        public var summary: String?
        public var hasGoal: Bool
        public var aliases: [String]
        public var formerRefs: [String]
        public var replacedBy: String?

        public init(purposeRef: String, parentRef: String? = nil, scope: String? = nil, scopeName: String? = nil,
                    status: String? = nil, title: String? = nil, summary: String? = nil, hasGoal: Bool = false,
                    aliases: [String] = [], formerRefs: [String] = [], replacedBy: String? = nil) {
            self.purposeRef = purposeRef; self.parentRef = parentRef; self.scope = scope; self.scopeName = scopeName
            self.status = status; self.title = title; self.summary = summary; self.hasGoal = hasGoal
            self.aliases = aliases; self.formerRefs = formerRefs; self.replacedBy = replacedBy
        }

        private enum CodingKeys: String, CodingKey {
            case purposeRef, parentRef, scope, scopeName, status, title, summary, goal, matchingHints, formerRefs, replacedBy
        }
        private struct Hints: Codable { var aliases: [String]? }
        private struct AnyObjectMarker: Codable {}

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            purposeRef = try c.decode(String.self, forKey: .purposeRef)
            parentRef = try c.decodeIfPresent(String.self, forKey: .parentRef)
            scope = try c.decodeIfPresent(String.self, forKey: .scope)
            scopeName = try c.decodeIfPresent(String.self, forKey: .scopeName)
            status = try c.decodeIfPresent(String.self, forKey: .status)
            title = try c.decodeIfPresent(String.self, forKey: .title)
            summary = try c.decodeIfPresent(String.self, forKey: .summary)
            hasGoal = try c.contains(.goal) && !c.decodeNil(forKey: .goal)
            aliases = (try c.decodeIfPresent(Hints.self, forKey: .matchingHints))?.aliases ?? []
            formerRefs = try c.decodeIfPresent([String].self, forKey: .formerRefs) ?? []
            replacedBy = try c.decodeIfPresent(String.self, forKey: .replacedBy)
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(purposeRef, forKey: .purposeRef)
            try c.encodeIfPresent(parentRef, forKey: .parentRef)
            try c.encodeIfPresent(scope, forKey: .scope)
            try c.encodeIfPresent(scopeName, forKey: .scopeName)
            try c.encodeIfPresent(status, forKey: .status)
            try c.encodeIfPresent(title, forKey: .title)
            try c.encodeIfPresent(summary, forKey: .summary)
            if hasGoal { try c.encode(AnyObjectMarker(), forKey: .goal) }
            if aliases.isEmpty == false { try c.encode(Hints(aliases: aliases), forKey: .matchingHints) }
            if formerRefs.isEmpty == false { try c.encode(formerRefs, forKey: .formerRefs) }
            try c.encodeIfPresent(replacedBy, forKey: .replacedBy)
        }
    }

    public private(set) var nodes: [String: Node] = [:]
    private var aliasToRef: [String: String] = [:]
    /// Commons `term_id` (`purpose.<name>`) → `mappings.purposeRef`.
    public var commonsMap: [String: String]

    public init(nodes: [Node] = [], commonsMap: [String: String] = [:]) {
        self.commonsMap = commonsMap
        for node in nodes { add(node) }
    }

    public mutating func add(_ node: Node) {
        nodes[node.purposeRef] = node
        for old in node.formerRefs { aliasToRef[old] = node.purposeRef }
    }

    // MARK: - Normalisation

    /// One canonical ref, or an error. With an empty registry only syntax and legacy forms are applied.
    public func normalize(_ raw: String) throws -> String {
        var ref = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = ref.last, ".,;:)".contains(last) { ref.removeLast() }
        guard ref.isEmpty == false else { throw PurposeRefNotationError(.empty, raw) }

        if ref.hasPrefix("purpose.") && ref.contains("://") == false {
            guard let mapped = commonsMap[ref] else { throw PurposeRefNotationError(.unmappedCommonsTerm, ref) }
            ref = mapped
        } else if ref.hasPrefix("candidate.") {
            ref = Self.scheme + ref.dropFirst("candidate.".count)
        } else if ref.hasPrefix(Self.scheme + "candidate.") {
            ref = Self.scheme + ref.dropFirst((Self.scheme + "candidate.").count)
        }
        if let error = Self.checkSyntax(ref) { throw error }

        var seen = Set<String>()
        while true {
            if nodes[ref] == nil, let target = aliasToRef[ref] { ref = target }
            guard let node = nodes[ref] else {
                if nodes.isEmpty { return ref }
                throw PurposeRefNotationError(.unknown, ref)
            }
            guard node.status == "retired" else { return ref }
            guard seen.insert(ref).inserted, let next = node.replacedBy else {
                throw PurposeRefNotationError(.retiredWithoutSuccessor, ref)
            }
            ref = next
        }
    }

    // MARK: - Node validation

    /// Human-readable problems; empty when the node follows the notation.
    public func validate(node: Node) -> [String] {
        var errors: [String] = []
        let ref = node.purposeRef
        if let error = Self.checkSyntax(ref) { errors.append(error.description) }
        if ref != Self.rootRef {
            if let parent = node.parentRef, parent.isEmpty == false {
                if nodes.isEmpty == false && nodes[parent] == nil { errors.append("\(ref): parentRef \(parent) finnes ikke") }
            } else {
                errors.append("\(ref): mangler parentRef")
            }
        }
        if let status = node.status, Self.statusValues.contains(status) {
            if status == "retired" && node.replacedBy == nil { errors.append("\(ref): retired uten replacedBy") }
            if status == "active" && node.aliases.isEmpty { errors.append("\(ref): active uten matchingHints.aliases") }
        } else {
            errors.append("\(ref): ugyldig status \(node.status ?? "nil")")
        }
        if let scope = node.scope, let rank = Self.scopeValues.firstIndex(of: scope) {
            if let names = Self.scopeNames[scope] {
                if names.contains(node.scopeName ?? "") == false {
                    errors.append("\(ref): scopeName \(node.scopeName ?? "nil") er ikke gyldig for scope \(scope)")
                }
            } else if node.scopeName != nil {
                errors.append("\(ref): scope \(scope) skal ikke ha scopeName")
            }
            if let parent = node.parentRef.flatMap({ nodes[$0] }), let parentScope = parent.scope,
               let parentRank = Self.scopeValues.firstIndex(of: parentScope), rank < parentRank {
                errors.append("\(ref): scope \(scope) er bredere enn forelderens \(parentScope)")
            }
        } else {
            errors.append("\(ref): ugyldig eller manglende scope \(node.scope ?? "nil")")
        }
        if (node.title ?? "").isEmpty { errors.append("\(ref): mangler title") }
        if (node.summary ?? "").isEmpty { errors.append("\(ref): mangler summary") }
        if node.hasGoal == false { errors.append("\(ref): mangler goal") }
        return errors
    }
}

public struct PurposeRefNotationError: Error, Equatable, CustomStringConvertible {
    /// Stable codes, shared with the Python reference and the fixtures.
    public enum Code: String, Codable {
        case notAString = "not-a-string"
        case empty
        case notAPurposeRef = "not-a-purpose-ref"
        case badSyntax = "bad-syntax"
        case tooLong = "too-long"
        case reservedFirstSegment = "reserved-first-segment"
        case unmappedCommonsTerm = "unmapped-commons-term"
        case unknown
        case retiredWithoutSuccessor = "retired-without-successor"
    }

    public let code: Code
    public let ref: String
    public let hint: String?

    public init(_ code: Code, _ ref: String, hint: String? = nil) {
        self.code = code; self.ref = ref; self.hint = hint
    }

    public var description: String {
        "\(code.rawValue): \(ref)" + (hint.map { " (forslag: \($0))" } ?? "")
    }
}
