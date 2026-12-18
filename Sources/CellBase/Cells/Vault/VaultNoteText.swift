// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

/// Pure text rules for vault notes: `[[wiki links]]`, renames, unlinked mentions,
/// folder paths and inline `#tags`. No cell state, so Python and Go can mirror it
/// against the same fixtures.
public enum VaultNoteText {
    /// One `[[…]]` occurrence. `target` is the part before `|` and `#`, trimmed.
    public struct WikiReference: Equatable {
        public var target: String
        public var heading: String?
        public var alias: String?
        /// Range of the whole `[[…]]` in the source string.
        public var range: Range<String.Index>
    }

    /// Prefix for a reference outside the vault, e.g. `[[wb:HD-0741]]`.
    public static let workbenchPrefix = "wb:"

    public static func wikiReferences(in text: String) -> [WikiReference] {
        var result: [WikiReference] = []
        var searchStart = text.startIndex
        while let open = text.range(of: "[[", range: searchStart..<text.endIndex) {
            guard let close = text.range(of: "]]", range: open.upperBound..<text.endIndex) else { break }
            let inner = String(text[open.upperBound..<close.lowerBound])
            searchStart = close.upperBound
            // A link never spans lines and never nests.
            if inner.contains("\n") || inner.contains("[[") { searchStart = open.upperBound; continue }
            var body = inner
            var alias: String?
            if let bar = body.firstIndex(of: "|") {
                alias = String(body[body.index(after: bar)...]).trimmingCharacters(in: .whitespaces)
                body = String(body[..<bar])
            }
            var heading: String?
            if let hash = body.firstIndex(of: "#") {
                heading = String(body[body.index(after: hash)...]).trimmingCharacters(in: .whitespaces)
                body = String(body[..<hash])
            }
            let target = body.trimmingCharacters(in: .whitespaces)
            guard !target.isEmpty else { continue }
            result.append(WikiReference(target: target, heading: heading, alias: alias, range: open.lowerBound..<close.upperBound))
        }
        return result
    }

    /// `wb:HD-0741` → `HD-0741`; nil for an ordinary note reference.
    public static func externalTarget(_ target: String) -> String? {
        guard target.lowercased().hasPrefix(workbenchPrefix) else { return nil }
        let id = String(target.dropFirst(workbenchPrefix.count)).trimmingCharacters(in: .whitespaces)
        return id.isEmpty ? nil : id
    }

    /// Folder path with single `/` separators and no leading or trailing slash. Empty = top.
    public static func normalizedPath(_ raw: String?) -> String {
        guard let raw else { return "" }
        return raw.split(separator: "/", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && $0 != "." && $0 != ".." }
            .joined(separator: "/")
    }

    /// Lowercased lookup key: a reference matches a note by title, or by `path/title`.
    public static func key(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespaces).lowercased()
    }

    public static func keys(title: String, path: String) -> [String] {
        let t = key(title)
        let p = normalizedPath(path)
        return p.isEmpty ? [t] : [t, key("\(p)/\(title.trimmingCharacters(in: .whitespaces))")]
    }

    /// Rewrites every `[[old…]]` that points at the renamed note to the new title,
    /// keeping heading and alias. `oldKeys` from `keys(title:path:)`.
    public static func rewritingReferences(in text: String, oldKeys: Set<String>, newTarget: String) -> String {
        let refs = wikiReferences(in: text).filter { oldKeys.contains(key($0.target)) }
        guard !refs.isEmpty else { return text }
        var output = text
        for ref in refs.reversed() {
            var replacement = "[[\(newTarget)"
            if let heading = ref.heading, !heading.isEmpty { replacement += "#\(heading)" }
            if let alias = ref.alias, !alias.isEmpty { replacement += "|\(alias)" }
            replacement += "]]"
            let lower = output.distance(from: text.startIndex, to: ref.range.lowerBound)
            let upper = output.distance(from: text.startIndex, to: ref.range.upperBound)
            let start = output.index(output.startIndex, offsetBy: lower)
            let end = output.index(output.startIndex, offsetBy: upper)
            output.replaceSubrange(start..<end, with: replacement)
        }
        return output
    }

    /// Every single-line `[[…]]`, also ones with no usable target (`[[#heading]]`, `[[ ]]`).
    static func bracketRanges(in text: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        var searchStart = text.startIndex
        while let open = text.range(of: "[[", range: searchStart..<text.endIndex),
              let close = text.range(of: "]]", range: open.upperBound..<text.endIndex) {
            let inner = text[open.upperBound..<close.lowerBound]
            if inner.contains("\n") || inner.contains("[[") { searchStart = open.upperBound; continue }
            ranges.append(open.lowerBound..<close.upperBound)
            searchStart = close.upperBound
        }
        return ranges
    }

    /// Text with every `[[…]]` blanked, so mention search does not count linked text.
    public static func textOutsideLinks(_ text: String) -> String {
        var output = text
        for range in bracketRanges(in: text).reversed() {
            let lower = text.distance(from: text.startIndex, to: range.lowerBound)
            let upper = text.distance(from: text.startIndex, to: range.upperBound)
            let start = output.index(output.startIndex, offsetBy: lower)
            let end = output.index(output.startIndex, offsetBy: upper)
            output.replaceSubrange(start..<end, with: String(repeating: " ", count: upper - lower))
        }
        return output
    }

    /// First place `title` occurs as a whole phrase outside links, case-insensitive,
    /// with up to 40 characters of context on each side, whitespace runs (and blanked links)
    /// collapsed to one space. Case-insensitive only, never diacritic-insensitive, so every
    /// runtime gives the same answer. Nil when it does not occur.
    public static func mentionSnippet(of title: String, in text: String) -> String? {
        let needle = title.trimmingCharacters(in: .whitespaces)
        guard needle.count >= 3 else { return nil }
        let haystack = textOutsideLinks(text)
        var searchStart = haystack.startIndex
        while let found = haystack.range(of: needle, options: [.caseInsensitive], range: searchStart..<haystack.endIndex) {
            let beforeOK = found.lowerBound == haystack.startIndex || !isWordCharacter(haystack[haystack.index(before: found.lowerBound)])
            let afterOK = found.upperBound == haystack.endIndex || !isWordCharacter(haystack[found.upperBound])
            if beforeOK && afterOK {
                let from = haystack.index(found.lowerBound, offsetBy: -40, limitedBy: haystack.startIndex) ?? haystack.startIndex
                let to = haystack.index(found.upperBound, offsetBy: 40, limitedBy: haystack.endIndex) ?? haystack.endIndex
                let core = haystack[from..<to].split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }).joined(separator: " ")
                return (from > haystack.startIndex ? "…" : "") + core + (to < haystack.endIndex ? "…" : "")
            }
            searchStart = found.upperBound
        }
        return nil
    }

    /// Inline `#tag` tokens (Obsidian style). A heading `# ` is not a tag, nor is `#` inside a word or link.
    public static func inlineTags(in text: String) -> [String] {
        let plain = textOutsideLinks(text)
        var tags: [String] = []
        var previous: Character = "\n"
        var index = plain.startIndex
        while index < plain.endIndex {
            let character = plain[index]
            if character == "#", !isWordCharacter(previous), previous != "#" {
                var end = plain.index(after: index)
                while end < plain.endIndex, isTagCharacter(plain[end]) { end = plain.index(after: end) }
                let tag = String(plain[plain.index(after: index)..<end])
                if !tag.isEmpty, tag.contains(where: { !$0.isNumber }) { tags.append(tag) }
                previous = end > plain.startIndex ? plain[plain.index(before: end)] : character
                index = end
                continue
            }
            previous = character
            index = plain.index(after: index)
        }
        return tags
    }

    private static func isWordCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "_"
    }

    private static func isTagCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "_" || character == "-" || character == "/"
    }
}

extension VaultNoteText {
    /// Turns the first whole-phrase mention of `title` outside links into a link.
    /// Keeps the author's wording: `[[Title|wording]]` when the case differs.
    public static func linkingFirstMention(of title: String, in text: String) -> String? {
        let needle = title.trimmingCharacters(in: .whitespaces)
        guard needle.count >= 3 else { return nil }
        let haystack = textOutsideLinks(text)
        var searchStart = haystack.startIndex
        while let found = haystack.range(of: needle, options: [.caseInsensitive], range: searchStart..<haystack.endIndex) {
            let beforeOK = found.lowerBound == haystack.startIndex || !isWordCharacterPublic(haystack[haystack.index(before: found.lowerBound)])
            let afterOK = found.upperBound == haystack.endIndex || !isWordCharacterPublic(haystack[found.upperBound])
            if beforeOK && afterOK {
                let lower = haystack.distance(from: haystack.startIndex, to: found.lowerBound)
                let upper = haystack.distance(from: haystack.startIndex, to: found.upperBound)
                var output = text
                let start = output.index(output.startIndex, offsetBy: lower)
                let end = output.index(output.startIndex, offsetBy: upper)
                let wording = String(output[start..<end])
                let link = wording == needle ? "[[\(needle)]]" : "[[\(needle)|\(wording)]]"
                output.replaceSubrange(start..<end, with: link)
                return output
            }
            searchStart = found.upperBound
        }
        return nil
    }

    static func isWordCharacterPublic(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "_"
    }
}
