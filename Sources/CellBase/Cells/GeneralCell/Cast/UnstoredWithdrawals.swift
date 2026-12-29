// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

/// The withdrawals of access that no write has included yet. They can only be
/// made once, so repeating one of these means trying to store it again.
struct UnstoredWithdrawals {
    enum Withdrawal: Hashable {
        case contract(String)
        case invitation(String)
    }

    /// The authorization revision each withdrawal is part of.
    private var revisions = [Withdrawal: Int]()
    private var storedRevision = 0
    private var isWriting = false
    private var encodedRevision: Int?

    func contains(_ withdrawal: Withdrawal) -> Bool { revisions[withdrawal] != nil }

    /// May come after the write that included it.
    mutating func note(_ withdrawal: Withdrawal, revision: Int) {
        if revision > storedRevision { revisions[withdrawal] = revision }
    }

    mutating func areStored(through revision: Int) {
        storedRevision = max(storedRevision, revision)
        revisions = revisions.filter { $0.value > storedRevision }
    }

    mutating func writeBegins() {
        isWriting = true
        encodedRevision = nil
    }

    /// The oldest counts when the Cell is encoded more than once meanwhile.
    mutating func didEncode(revision: Int) {
        if isWriting { encodedRevision = min(encodedRevision ?? revision, revision) }
    }

    mutating func writeEnds(succeeded: Bool) {
        isWriting = false
        if succeeded, let encodedRevision { areStored(through: encodedRevision) }
    }
}
