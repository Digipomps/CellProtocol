// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

/// The composition a purpose node declares in the register (Book 36,
/// `haven_purpose_composition_v0`): `{"kind": "allOf"}`,
/// `{"kind": "sequence"}`, `{"kind": "anyOf", "min": 2}`,
/// `{"kind": "firstOf"}`, `{"kind": "not"}` or
/// `{"kind": "invariant", "over": "<purposeRef>"}`.
///
/// The register is the one place a composition is written. This type reads
/// that form and turns it into the `PurposeComposition` the runtime evaluates,
/// so there is no second notation to keep in step. The operator stands on the
/// purpose that is composed; it is never a purpose node of its own, and a
/// composition never grants a right.
public struct PurposeCompositionDeclaration: Codable, Equatable, Sendable {
    public var kind: String
    /// `anyOf` only: how many members must be fulfilled. Default 1.
    public var min: Int?
    /// `invariant` only: the collection the conditions hold over.
    public var over: String?
    /// `allOf`, `anyOf` and `not` only (Book 36 §3.7): the parts, when they lie
    /// elsewhere in the tree. Without it the parts are the node's own children.
    /// Listing a part gives it no new parent and grants nothing.
    public var members: [String]?

    public init(kind: String, min: Int? = nil, over: String? = nil, members: [String]? = nil) {
        self.kind = kind
        self.min = min
        self.over = over
        self.members = members
    }
}

/// A purpose node as the register lists it, with only the fields a
/// composition is resolved from.
public struct PurposeCompositionNode: Codable, Equatable, Sendable {
    public var purposeRef: String
    public var parentRef: String?
    public var composition: PurposeCompositionDeclaration?
    public var childOrder: [String]?

    public init(
        purposeRef: String,
        parentRef: String? = nil,
        composition: PurposeCompositionDeclaration? = nil,
        childOrder: [String]? = nil
    ) {
        self.purposeRef = purposeRef
        self.parentRef = parentRef
        self.composition = composition
        self.childOrder = childOrder
    }
}

public enum PurposeCompositionDeclarationError: Error, Equatable, Sendable {
    /// The kind is not one the register defines.
    case unknownKind(String)
    /// `invariant` constrains the steps of a build; it says nothing about
    /// when an owner's purpose is fulfilled, so the runtime does not evaluate it.
    case notEvaluatedAtRuntime(String)
    /// `not` turns exactly one purpose around.
    case notRequiresOneMember(Int)
    /// A composition over nothing says nothing.
    case noMembers
    /// `anyOf.min` must be between 1 and the number of members.
    case minOutOfRange(min: Int, members: Int)
    /// `min` belongs to `anyOf` and `over` to `invariant`.
    case unexpectedField(kind: String, field: String)
    /// The same member is listed twice.
    case duplicateMember(String)
    /// `members` belongs to `allOf`, `anyOf` and `not`; the ordered kinds follow the
    /// node's own children.
    case membersNotAllowed(kind: String)
    /// A node has either children of its own or `members`, not both.
    case membersWithChildren(String)
    /// A part, or the purpose asked for, is not in the register.
    case unknownPurpose(String)
    /// The parts lead back to the purpose itself.
    case cyclicMember(String)
    /// A node with children declares no composition; there is no default.
    case missingComposition(String)
    /// `childOrder` must list every child exactly once, and `sequence` and
    /// `firstOf` require it.
    case childOrderMismatch(String)
}

public extension PurposeComposition {

    /// The runtime composition for a register declaration.
    ///
    /// - Parameters:
    ///   - declaration: what the node declares.
    ///   - members: the purposes it is composed of, in their defined order
    ///     (the node's children, or the `members` it lists). `resolved(for:in:)`
    ///     finds them from the register.
    ///
    /// `anyOf` with `min` above 1 is the quorum (`atLeast`). `firstOf` is an
    /// ordered `anyOf`: the first fulfilled member settles it, and
    /// `settledMember(in:)` tells which one.
    init(declaration: PurposeCompositionDeclaration, members: [String]) throws {
        guard members.isEmpty == false else { throw PurposeCompositionDeclarationError.noMembers }
        var seen = Set<String>()
        for member in members where seen.insert(member).inserted == false {
            throw PurposeCompositionDeclarationError.duplicateMember(member)
        }
        if declaration.kind != "anyOf", declaration.min != nil {
            throw PurposeCompositionDeclarationError.unexpectedField(kind: declaration.kind, field: "min")
        }
        if declaration.kind != "invariant", declaration.over != nil {
            throw PurposeCompositionDeclarationError.unexpectedField(kind: declaration.kind, field: "over")
        }
        self = try PurposeComposition.combined(declaration, parts: members.map { PurposeComposition.leaf($0) })
    }

    private static func combined(
        _ declaration: PurposeCompositionDeclaration,
        parts: [PurposeComposition]
    ) throws -> PurposeComposition {
        switch declaration.kind {
        case "allOf":
            return .allOf(parts)
        case "sequence":
            return .sequence(parts)
        case "anyOf":
            let required = declaration.min ?? 1
            guard required >= 1, required <= parts.count else {
                throw PurposeCompositionDeclarationError.minOutOfRange(min: required, members: parts.count)
            }
            return required == 1 ? .anyOf(parts) : .atLeast(requiredCount: required, children: parts)
        case "firstOf":
            return .anyOf(parts)
        case "not":
            guard parts.count == 1, let part = parts.first else {
                throw PurposeCompositionDeclarationError.notRequiresOneMember(parts.count)
            }
            return .not(part)
        case "invariant":
            throw PurposeCompositionDeclarationError.notEvaluatedAtRuntime(declaration.kind)
        default:
            throw PurposeCompositionDeclarationError.unknownKind(declaration.kind)
        }
    }

    /// The runtime composition for a purpose in the register, with its parts
    /// resolved: the node's own children, or the `members` it lists, each
    /// part itself resolved when it is a collection. A purpose without parts
    /// is a leaf.
    static func resolved(
        for purposeRef: String,
        in nodes: [PurposeCompositionNode]
    ) throws -> PurposeComposition {
        var byRef = [String: PurposeCompositionNode]()
        var children = [String: [String]]()
        for node in nodes {
            byRef[node.purposeRef] = node
            if let parent = node.parentRef {
                children[parent, default: []].append(node.purposeRef)
            }
        }
        return try resolve(purposeRef, byRef: byRef, children: children, path: [])
    }

    private static func resolve(
        _ purposeRef: String,
        byRef: [String: PurposeCompositionNode],
        children: [String: [String]],
        path: [String]
    ) throws -> PurposeComposition {
        guard let node = byRef[purposeRef] else {
            throw PurposeCompositionDeclarationError.unknownPurpose(purposeRef)
        }
        let own = children[purposeRef] ?? []
        guard let declaration = node.composition else {
            guard own.isEmpty else { throw PurposeCompositionDeclarationError.missingComposition(purposeRef) }
            return .leaf(purposeRef)
        }
        let parts: [String]
        if let members = declaration.members {
            guard ["allOf", "anyOf", "not"].contains(declaration.kind) else {
                throw PurposeCompositionDeclarationError.membersNotAllowed(kind: declaration.kind)
            }
            guard own.isEmpty else { throw PurposeCompositionDeclarationError.membersWithChildren(purposeRef) }
            parts = members
        } else if let order = node.childOrder {
            guard order.count == own.count, Set(order) == Set(own) else {
                throw PurposeCompositionDeclarationError.childOrderMismatch(purposeRef)
            }
            parts = order
        } else {
            guard declaration.kind != "sequence", declaration.kind != "firstOf" else {
                throw PurposeCompositionDeclarationError.childOrderMismatch(purposeRef)
            }
            parts = own
        }
        // Checks the declaration against its parts before any part is resolved.
        _ = try PurposeComposition(declaration: declaration, members: parts)
        let nextPath = path + [purposeRef]
        let resolvedParts = try parts.map { part -> PurposeComposition in
            guard nextPath.contains(part) == false else {
                throw PurposeCompositionDeclarationError.cyclicMember(part)
            }
            return try resolve(part, byRef: byRef, children: children, path: nextPath)
        }
        return try combined(declaration, parts: resolvedParts)
    }

    /// For a `firstOf`: the first member, in the defined order, that is
    /// fulfilled. Nil when none is.
    func settledMember(in context: PurposeCompositionEvaluationContext) -> String? {
        affirmedLeafPurposeRefs.first { context.latestResolution(for: $0) != nil }
    }
}
