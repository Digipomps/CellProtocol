// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

/// The composition a purpose node declares in the register (Book 36,
/// `haven_purpose_composition_v0`): `{"kind": "allOf"}`,
/// `{"kind": "sequence"}`, `{"kind": "anyOf", "min": 2}`,
/// `{"kind": "firstOf"}` or `{"kind": "invariant", "over": "<purposeRef>"}`.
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

    public init(kind: String, min: Int? = nil, over: String? = nil) {
        self.kind = kind
        self.min = min
        self.over = over
    }
}

public enum PurposeCompositionDeclarationError: Error, Equatable, Sendable {
    /// The kind is not one the register defines.
    case unknownKind(String)
    /// `invariant` constrains the steps of a build; it says nothing about
    /// when an owner's purpose is fulfilled, so the runtime does not evaluate it.
    case notEvaluatedAtRuntime(String)
    /// A composition over nothing says nothing.
    case noMembers
    /// `anyOf.min` must be between 1 and the number of members.
    case minOutOfRange(min: Int, members: Int)
    /// `min` belongs to `anyOf` and `over` to `invariant`.
    case unexpectedField(kind: String, field: String)
    /// The same member is listed twice.
    case duplicateMember(String)
}

public extension PurposeComposition {

    /// The runtime composition for a register declaration.
    ///
    /// - Parameters:
    ///   - declaration: what the node declares.
    ///   - members: the purposes it is composed of, in their defined order
    ///     (the node's children, or the members it lists).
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
        let leaves = members.map { PurposeComposition.leaf($0) }
        switch declaration.kind {
        case "allOf":
            self = .allOf(leaves)
        case "sequence":
            self = .sequence(leaves)
        case "anyOf":
            let required = declaration.min ?? 1
            guard required >= 1, required <= members.count else {
                throw PurposeCompositionDeclarationError.minOutOfRange(min: required, members: members.count)
            }
            self = required == 1 ? .anyOf(leaves) : .atLeast(requiredCount: required, children: leaves)
        case "firstOf":
            self = .anyOf(leaves)
        case "invariant":
            throw PurposeCompositionDeclarationError.notEvaluatedAtRuntime(declaration.kind)
        default:
            throw PurposeCompositionDeclarationError.unknownKind(declaration.kind)
        }
    }

    /// For a `firstOf`: the first member, in the defined order, that is
    /// fulfilled. Nil when none is.
    func settledMember(in context: PurposeCompositionEvaluationContext) -> String? {
        leafPurposeRefs.first { context.latestResolution(for: $0) != nil }
    }
}
