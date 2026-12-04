// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

/// The written form of a purpose reference, as decided in the purpose notation
/// (`CellProtocolDocuments/Book/haven_purpose_notation_v1.json`, `ref`).
///
/// This checks the form only. It does not know the registry (Book 23), so it
/// cannot say whether a well-formed ref exists, has been renamed or retired.
/// That check belongs to the hosts that can read the registry from disk.
///
/// Rules (mirrors `Notation.check_syntax` in `purpose_notation.py`):
/// - starts with `purpose://`
/// - at most 128 characters
/// - segments separated by `.`, each segment lowercase ASCII letters and digits,
///   with single hyphens between runs: `^purpose://[a-z0-9]+(?:-[a-z0-9]+)*(?:\.[a-z0-9]+(?:-[a-z0-9]+)*)*$`
/// - the first segment is not a status word (`candidate`, `draft`, …), except
///   for the special refs `purpose://root` and `purpose://prompt.unknown`.
///
/// purposeRef: purpose://purpose-refs.read-and-required
public enum PurposeRefFormat {
    public static let scheme = "purpose://"
    public static let maxLength = 128
    public static let reservedFirstSegments: Set<String> = [
        "candidate", "draft", "active", "retired", "unknown", "local", "tmp"
    ]
    /// Refs that are valid although their first segment may be reserved.
    public static let specialRefs: Set<String> = ["purpose://root", "purpose://prompt.unknown"]
    /// What matching falls back to when a prompt or a record names no valid purpose.
    public static let unknownRef = "purpose://prompt.unknown"

    /// Failure codes, spelled as in the notation fixtures so every implementation
    /// (Python, Swift, Kotlin) can be compared on the same file.
    public enum Failure: String, Error, Equatable, CaseIterable {
        case empty = "empty"
        case notAPurposeRef = "not-a-purpose-ref"
        case badSyntax = "bad-syntax"
        case tooLong = "too-long"
        case reservedFirstSegment = "reserved-first-segment"
        /// A commons term id (`purpose.<name>`) was given. Mapping it needs the
        /// commons taxonomy, which this type does not read.
        case unmappedCommonsTerm = "unmapped-commons-term"
    }

    /// Why `ref` is not a canonical purpose ref, or `nil` when it is.
    /// The input is checked as given: no trimming, no rewriting.
    public static func validate(_ ref: String) -> Failure? {
        guard ref.hasPrefix(scheme) else { return .notAPurposeRef }
        guard ref.unicodeScalars.count <= maxLength else { return .tooLong }
        let body = ref.dropFirst(scheme.count)
        guard hasCanonicalSyntax(body) else { return .badSyntax }
        let first = body.split(separator: ".", omittingEmptySubsequences: false).first.map(String.init) ?? ""
        if reservedFirstSegments.contains(first) && !specialRefs.contains(ref) {
            return .reservedFirstSegment
        }
        return nil
    }

    public static func isValid(_ ref: String) -> Bool {
        validate(ref) == nil
    }

    /// Rewrites the one legacy form the notation retires: `purpose://candidate.<rest>`
    /// (and the scheme-less `candidate.<rest>`) becomes `purpose://<rest>`.
    /// Surrounding whitespace is ignored. Returns `nil` for every other input,
    /// and when the rewritten ref is still not valid. It never guesses.
    public static func normalizeLegacy(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let rest: Substring
        if trimmed.hasPrefix(scheme + "candidate.") {
            rest = trimmed.dropFirst((scheme + "candidate.").count)
        } else if trimmed.hasPrefix("candidate.") {
            rest = trimmed.dropFirst("candidate.".count)
        } else {
            return nil
        }
        let candidate = scheme + rest
        return isValid(candidate) ? candidate : nil
    }

    /// The registry-free part of the notation's `normalize`: trim whitespace and
    /// trailing punctuation, rewrite the legacy candidate form, then check the
    /// form. Renames (`formerRefs`), retired refs and existence need the registry
    /// and are not handled here; commons term ids fail with `.unmappedCommonsTerm`.
    public static func normalize(_ raw: String) -> Result<String, Failure> {
        var ref = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = ref.last, ".,;:)".contains(last) {
            ref.removeLast()
        }
        guard !ref.isEmpty else { return .failure(.empty) }
        if ref.hasPrefix("purpose.") && !ref.contains("://") {
            return .failure(.unmappedCommonsTerm)
        }
        if ref.hasPrefix("candidate.") {
            ref = scheme + ref.dropFirst("candidate.".count)
        } else if ref.hasPrefix(scheme + "candidate.") {
            ref = scheme + ref.dropFirst((scheme + "candidate.").count)
        }
        if let failure = validate(ref) {
            return .failure(failure)
        }
        return .success(ref)
    }

    /// Splits refs into the ones that are valid (legacy candidate refs rewritten)
    /// and the ones that are not. Order of first appearance is kept; duplicates
    /// are dropped. Used where old data is read, so nothing crashes on it and the
    /// rejected refs can still be counted.
    public static func partition(_ refs: [String]) -> (valid: [String], invalid: [String]) {
        var valid = [String]()
        var invalid = [String]()
        var seenValid = Set<String>()
        var seenInvalid = Set<String>()
        for raw in refs {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if let ref = isValid(trimmed) ? trimmed : normalizeLegacy(trimmed) {
                if seenValid.insert(ref).inserted { valid.append(ref) }
            } else if seenInvalid.insert(trimmed).inserted {
                invalid.append(trimmed)
            }
        }
        return (valid, invalid)
    }

    private static func hasCanonicalSyntax(_ body: Substring) -> Bool {
        let segments = body.split(separator: ".", omittingEmptySubsequences: false)
        guard !segments.isEmpty else { return false }
        for segment in segments {
            let runs = segment.split(separator: "-", omittingEmptySubsequences: false)
            for run in runs {
                guard !run.isEmpty else { return false }
                for scalar in run.unicodeScalars {
                    let isLower = scalar.value >= 0x61 && scalar.value <= 0x7A
                    let isDigit = scalar.value >= 0x30 && scalar.value <= 0x39
                    guard isLower || isDigit else { return false }
                }
            }
        }
        return true
    }
}
