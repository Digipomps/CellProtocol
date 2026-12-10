// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

/// Reading refs from stored or received data, without a registry.
///
/// `normalize(_:)` handles one ref and throws. Old configurations hold lists that mix
/// refs, the legacy candidate form and free text, and decoding must not fail on them.
/// These helpers split such a list into refs that have the notation's form and values
/// that do not, so nothing downstream matches on free text and the rest can be counted.
///
/// purposeRef: purpose://purpose-refs.read-and-required
extension PurposeRefNotation {
    /// What matching falls back to when a prompt or a record names no valid purpose.
    public static let unknownRef = "purpose://prompt.unknown"

    /// The registry-free `normalize`: the same trimming of whitespace and trailing
    /// `.,;:)`, the same rewrite of `purpose://candidate.<x>`, then the form check.
    /// Commons term ids fail with `.unmappedCommonsTerm`; renames and retired refs
    /// need the registry and are not handled here.
    public static func normalizeForm(_ raw: String) -> Result<String, PurposeRefNotationError> {
        do {
            return .success(try PurposeRefNotation().normalize(raw))
        } catch let error as PurposeRefNotationError {
            return .failure(error)
        } catch {
            return .failure(PurposeRefNotationError(.badSyntax, raw))
        }
    }

    /// Rewrites the one legacy form the notation retires, `purpose://candidate.<rest>`
    /// (and the scheme-less `candidate.<rest>`), into `purpose://<rest>`. Returns `nil`
    /// for every other input, including refs that are already canonical, and when the
    /// rewritten ref is still not valid. It never guesses.
    public static func normalizeLegacy(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(scheme + "candidate.") || trimmed.hasPrefix("candidate.") else { return nil }
        guard case .success(let ref) = normalizeForm(trimmed) else { return nil }
        return ref
    }

    /// Splits refs into those with the notation's form (legacy candidate refs rewritten,
    /// surrounding whitespace and trailing `.,;:)` removed, as `normalize` does) and those
    /// without. Order of first appearance is kept and duplicates are dropped. Empty
    /// values are skipped. Commons term ids (`purpose.<name>`) go to `invalid`: mapping
    /// them needs the commons taxonomy.
    public static func partition(_ refs: [String]) -> (valid: [String], invalid: [String]) {
        var valid = [String]()
        var invalid = [String]()
        var seenValid = Set<String>()
        var seenInvalid = Set<String>()
        for raw in refs {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if case .success(let ref) = normalizeForm(trimmed) {
                if seenValid.insert(ref).inserted { valid.append(ref) }
            } else if seenInvalid.insert(trimmed).inserted {
                invalid.append(trimmed)
            }
        }
        return (valid, invalid)
    }

    /// Whether a stored or received ref is acceptable exactly as written: the
    /// notation's form, or exactly the legacy `purpose://candidate.<rest>` form
    /// whose rewrite has the notation's form. Nothing is trimmed, so a signed
    /// value is judged as it stands. Validators use this instead of their own
    /// prefix checks or patterns (F0).
    public static func isAcceptedAsWritten(_ ref: String) -> Bool {
        if isValid(ref) { return true }
        let legacy = scheme + "candidate."
        guard ref.hasPrefix(legacy), let rewritten = normalizeLegacy(ref) else { return false }
        return rewritten == scheme + ref.dropFirst(legacy.count)
    }

    /// A ref for new data: the notation's form as written, or the exact legacy
    /// candidate form rewritten to it. `nil` for everything else.
    public static func canonicalForNewData(_ ref: String) -> String? {
        if isValid(ref) { return ref }
        guard isAcceptedAsWritten(ref) else { return nil }
        return normalizeLegacy(ref)
    }
}
