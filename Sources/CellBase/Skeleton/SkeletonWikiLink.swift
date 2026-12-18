// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

/// The parts of a `[[target#heading|alias]]` link in skeleton rich Markdown
/// (PDD notathvelv WP7). The web renderer (`parseWikiLinkBody` in
/// skeleton-runtime.js) and CellApple parse links the same way, so a click
/// sends the same `{target, heading, alias, title}` payload on both.
public struct SkeletonWikiLink: Equatable, Sendable {
    public var target: String
    public var heading: String
    public var alias: String

    public init(body: String) {
        let left: Substring
        if let pipe = body.firstIndex(of: "|") {
            left = body[..<pipe]
            alias = body[body.index(after: pipe)...].trimmingCharacters(in: .whitespaces)
        } else {
            left = Substring(body)
            alias = ""
        }
        if let hash = left.firstIndex(of: "#") {
            target = left[..<hash].trimmingCharacters(in: .whitespaces)
            heading = left[left.index(after: hash)...].trimmingCharacters(in: .whitespaces)
        } else {
            target = left.trimmingCharacters(in: .whitespaces)
            heading = ""
        }
    }

    /// The text shown for the link: the alias, else `target › heading` (as the web renderer), else the target.
    public var label: String {
        if alias.isEmpty == false { return alias }
        if heading.isEmpty == false { return "\(target) › \(heading)" }
        return target
    }
}
