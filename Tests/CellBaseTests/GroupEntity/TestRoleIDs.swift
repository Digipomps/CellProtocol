// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
@testable import CellBase

// purpose://candidate.informasjonssystemer-gruppeentitet.role-node
//
// The role ids the tests use. They mean nothing, like every role id a group
// makes (`GroupIdentifier`): which role owns the group and which one a member
// holds is said by the policy, never by these names. The Swift names are for
// reading the tests only; the code under test never sees them.
enum TestRole {
    static let owner = OrganizationRole(rawValue: "q7f2k9m4x1ta")
    static let moderator = OrganizationRole(rawValue: "m8c3v6n2p5wb")
    static let member = OrganizationRole(rawValue: "h4j9s2d7l3ec")
    static let student = "t6g1b8z5r2nd"
    static let researcher = "y3w7e1u9i4of"
    static let supervisor = "p2a6s9d4f8gh"
    static let alumnus = "c5x8r1t4y7ui"
}
