// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

// purpose://candidate.informasjonssystemer-gruppeentitet.role-node
//
// A role, a rule or a template a group or a template makes is pointed at by
// an id that means nothing: ASCII `[a-z0-9-]`, exactly `length` characters.
// What a person sees is a label, looked up by the id. No code recognises a
// role by its word; the policy says which role owns the group and which role
// a membership credential carries (`ownerRoleID`, `memberRoleID`).
//
// The check runs on the bytes as given: nothing is trimmed, folded or
// normalised first, so Swift, Python and Go accept and refuse the same ids.
// Python and Go copy `length` and the alphabet.

public enum GroupIdentifier {
    /// Every id is exactly this many characters.
    public static let length = 12
    /// The characters an id may hold.
    public static let alphabet = "abcdefghijklmnopqrstuvwxyz0123456789-"

    private static let allowed = Set(alphabet.utf8)

    /// True for an id of exactly `length` bytes, each in `alphabet`.
    public static func isValid(_ id: String) -> Bool {
        let bytes = Array(id.utf8)
        return bytes.count == length && bytes.allSatisfy { allowed.contains($0) }
    }

    /// A fresh id that means nothing, from the letters and digits of the
    /// alphabet. Used where a group is made at runtime and no definition
    /// names the id.
    public static func random() -> String {
        let pool = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        var generator = SystemRandomNumberGenerator()
        return String((0..<length).map { _ in pool[Int.random(in: 0..<pool.count, using: &generator)] })
    }
}
