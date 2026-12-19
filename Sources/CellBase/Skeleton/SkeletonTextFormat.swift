// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

//
//  SkeletonTextFormat.swift
//  CellBase
//
//  skeleton-spec/1.3-utkast, avsnitt 14: `format` på Text og den normative
//  markdown-tolkningen. Ren funksjon uten UI, testet av samsvarsfixturene i
//  Fixtures/SkeletonConformance/1.3-utkast/text-format.json. Web har samme regler
//  i CellScaffold `Public/js/skeleton-spec-rules.js` (`parseMarkdown`).
//
//  Rendereren tegner bare det denne filen returnerer. HTML tolkes aldri.
//

import Foundation

/// 14.1: `"plain"` (standard) eller `"markdown"`. Åpen verdi (1.4a).
public enum SkeletonTextFormat: String, Codable, Equatable {
    case plain
    case markdown

    /// Ukjent verdi eller manglende felt gir `.plain`.
    public static func resolve(_ raw: String?) -> SkeletonTextFormat {
        guard let raw, let format = SkeletonTextFormat(rawValue: raw) else { return .plain }
        return format
    }
}

/// 14.3: én bit løpetekst.
public struct SkeletonInlineRun: Equatable {
    public var text: String
    public var strong: Bool
    public var emphasis: Bool
    public var code: Bool
    public var href: String?

    public init(text: String, strong: Bool = false, emphasis: Bool = false, code: Bool = false, href: String? = nil) {
        self.text = text
        self.strong = strong
        self.emphasis = emphasis
        self.code = code
        self.href = href
    }

    func sameAttributes(as other: SkeletonInlineRun) -> Bool {
        strong == other.strong && emphasis == other.emphasis && code == other.code && href == other.href
    }

    /// Fixtureformen (5.2): `{"text"}` pluss sanne flagg og `href` når satt.
    public var jsonObject: [String: Any] {
        var object: [String: Any] = ["text": text]
        if strong { object["strong"] = true }
        if emphasis { object["emphasis"] = true }
        if code { object["code"] = true }
        if let href { object["href"] = href }
        return object
    }
}

/// 14.2: én blokk.
public enum SkeletonMarkdownBlock: Equatable {
    case paragraph([SkeletonInlineRun])
    case heading(level: Int, [SkeletonInlineRun])
    case bulletList([[SkeletonInlineRun]])
    case orderedList(start: Int, [[SkeletonInlineRun]])
    case quote([SkeletonInlineRun])
    case code(language: String?, text: String)
    case table(header: [[SkeletonInlineRun]], rows: [[[SkeletonInlineRun]]])

    public var jsonObject: [String: Any] {
        func runs(_ list: [SkeletonInlineRun]) -> [[String: Any]] { list.map(\.jsonObject) }
        switch self {
        case .paragraph(let inlines): return ["type": "paragraph", "inlines": runs(inlines)]
        case .heading(let level, let inlines): return ["type": "heading", "level": level, "inlines": runs(inlines)]
        case .bulletList(let items): return ["type": "bulletList", "items": items.map(runs)]
        case .orderedList(let start, let items): return ["type": "orderedList", "start": start, "items": items.map(runs)]
        case .quote(let inlines): return ["type": "quote", "inlines": runs(inlines)]
        case .code(let language, let text): return ["type": "code", "language": language as Any? ?? NSNull(), "text": text]
        case .table(let header, let rows): return ["type": "table", "header": header.map(runs), "rows": rows.map { $0.map(runs) }]
        }
    }
}

public enum SkeletonMarkdown {
    private static let escapable: Set<Character> = ["\\", "`", "*", "_", "[", "]", "(", ")", "#", "-", ">", "|", "!"]
    private static let linkSchemes: Set<String> = ["http", "https", "mailto"]

    // MARK: - Løpetekst (14.3)

    private struct Attributes {
        var strong = false
        var emphasis = false
        var href: String?
    }

    private static func isSpace(_ ch: Character?) -> Bool { ch == " " || ch == "\t" || ch == "\n" }
    private static func isAlnum(_ ch: Character?) -> Bool {
        guard let ch else { return false }
        return ch.isLetter || ch.isNumber
    }

    private static func at(_ text: [Character], _ index: Int) -> Character? {
        index >= 0 && index < text.count ? text[index] : nil
    }

    private static func starts(_ text: [Character], _ needle: [Character], at index: Int) -> Bool {
        guard index >= 0, index + needle.count <= text.count else { return false }
        for offset in 0..<needle.count where text[index + offset] != needle[offset] { return false }
        return true
    }

    private static func indexOf(_ text: [Character], _ needle: [Character], from start: Int) -> Int? {
        var i = max(start, 0)
        while i + needle.count <= text.count {
            if starts(text, needle, at: i) { return i }
            i += 1
        }
        return nil
    }

    /// URL-skjemaet i små bokstaver, eller nil.
    static func scheme(of href: String) -> String? {
        guard let colon = href.firstIndex(of: ":") else { return nil }
        let candidate = href[href.startIndex..<colon]
        guard let first = candidate.first, first.isASCII, first.isLetter else { return nil }
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789+.-")
        guard candidate.allSatisfy({ allowed.contains($0) }) else { return nil }
        return candidate.lowercased()
    }

    private static func findCloser(_ text: [Character], open: Int, delimiter: [Character]) -> Int? {
        let size = delimiter.count
        guard let first = at(text, open + size), isSpace(first) == false else { return nil }
        if delimiter == ["_"] && isAlnum(at(text, open - 1)) { return nil }
        var i = open + size + 1
        while i <= text.count - size {
            let ch = text[i]
            if ch == "\\", let next = at(text, i + 1), escapable.contains(next) { i += 2; continue }
            if ch == "`", let end = indexOf(text, ["`"], from: i + 1) { i = end + 1; continue }
            if starts(text, delimiter, at: i) && isSpace(at(text, i - 1)) == false {
                if delimiter == ["*", "*"] && at(text, i + 2) == "*" { return i + 1 }
                if delimiter == ["*"] && (at(text, i + 1) == "*" || at(text, i - 1) == "*") { i += 1; continue }
                if delimiter == ["_"] && isAlnum(at(text, i + 1)) { i += 1; continue }
                return i
            }
            i += 1
        }
        return nil
    }

    public static func parseInline(_ text: String) -> [SkeletonInlineRun] {
        merge(parseInline(Array(text), Attributes(), links: true))
    }

    private static func parseInline(_ text: [Character], _ attrs: Attributes, links: Bool) -> [SkeletonInlineRun] {
        var runs: [SkeletonInlineRun] = []
        var buffer = ""
        func push(_ value: String, code: Bool = false) {
            guard value.isEmpty == false else { return }
            runs.append(SkeletonInlineRun(text: value, strong: attrs.strong, emphasis: attrs.emphasis, code: code, href: attrs.href))
        }
        func flush() { push(buffer); buffer = "" }
        var i = 0
        while i < text.count {
            let ch = text[i]
            if ch == "\\", let next = at(text, i + 1), escapable.contains(next) { buffer.append(next); i += 2; continue }
            if ch == "`" {
                if let end = indexOf(text, ["`"], from: i + 1) {
                    flush(); push(String(text[(i + 1)..<end]), code: true); i = end + 1; continue
                }
                buffer.append(ch); i += 1; continue
            }
            if ch == "[" && links {
                if let close = indexOf(text, ["]", "("], from: i + 1), close > i + 1,
                   let end = indexOf(text, [")"], from: close + 2) {
                    let label = Array(text[(i + 1)..<close])
                    let href = String(text[(close + 2)..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if href.isEmpty == false, href.contains(where: { $0.isWhitespace }) == false, label.contains("\n") == false {
                        flush()
                        var inner = attrs
                        if let scheme = scheme(of: href), linkSchemes.contains(scheme) { inner.href = href }
                        runs.append(contentsOf: parseInline(label, inner, links: false))
                        i = end + 1; continue
                    }
                }
                buffer.append(ch); i += 1; continue
            }
            if ch == "*" && at(text, i + 1) == "*" {
                if let end = findCloser(text, open: i, delimiter: ["*", "*"]) {
                    flush()
                    var inner = attrs; inner.strong = true
                    runs.append(contentsOf: parseInline(Array(text[(i + 2)..<end]), inner, links: links))
                    i = end + 2; continue
                }
                buffer.append("**"); i += 2; continue
            }
            if ch == "*" || ch == "_" {
                if let end = findCloser(text, open: i, delimiter: [ch]) {
                    flush()
                    var inner = attrs; inner.emphasis = true
                    runs.append(contentsOf: parseInline(Array(text[(i + 1)..<end]), inner, links: links))
                    i = end + 1; continue
                }
                buffer.append(ch); i += 1; continue
            }
            buffer.append(ch); i += 1
        }
        flush()
        return merge(runs)
    }

    private static func merge(_ runs: [SkeletonInlineRun]) -> [SkeletonInlineRun] {
        var merged: [SkeletonInlineRun] = []
        for run in runs where run.text.isEmpty == false {
            if let last = merged.last, last.sameAttributes(as: run) {
                merged[merged.count - 1].text += run.text
            } else {
                merged.append(run)
            }
        }
        return merged
    }

    // MARK: - Blokker (14.2)

    private enum LineKind { case fence, blank, heading, bullet, ordered, quote, table, paragraph }

    private static func stripIndent(_ line: String) -> Substring {
        line.drop(while: { $0 == " " || $0 == "\t" })
    }

    private static func headingMatch(_ line: String) -> (level: Int, text: String)? {
        var level = 0
        var index = line.startIndex
        while index < line.endIndex, line[index] == "#", level < 4 { level += 1; index = line.index(after: index) }
        guard (1...3).contains(level), index < line.endIndex, line[index] == " " else { return nil }
        return (level, String(line[line.index(after: index)...]))
    }

    private static func orderedMatch(_ stripped: Substring) -> (number: Int, text: String)? {
        let digits = stripped.prefix(while: { $0.isASCII && $0.isNumber })
        guard (1...9).contains(digits.count) else { return nil }
        let rest = stripped.dropFirst(digits.count)
        guard let marker = rest.first, marker == "." || marker == ")" else { return nil }
        let afterMarker = rest.dropFirst()
        guard afterMarker.first == " " else { return nil }
        return (Int(digits) ?? 0, String(afterMarker.dropFirst()))
    }

    private static func isBullet(_ stripped: Substring) -> Bool {
        stripped.hasPrefix("- ") || stripped.hasPrefix("* ")
    }

    /// `^\s*\|?\s*:?-+:?\s*(\|\s*:?-+:?\s*)*\|?\s*$`
    static func isTableSeparator(_ line: String) -> Bool {
        var body = line.trimmingCharacters(in: .whitespaces)
        if body.hasPrefix("|") { body.removeFirst() }
        if body.hasSuffix("|") { body.removeLast() }
        let cells = body.split(separator: "|", omittingEmptySubsequences: false)
        guard cells.isEmpty == false else { return false }
        for cell in cells {
            var trimmed = cell.trimmingCharacters(in: .whitespaces)[...]
            if trimmed.hasPrefix(":") { trimmed = trimmed.dropFirst() }
            if trimmed.hasSuffix(":") { trimmed = trimmed.dropLast() }
            guard trimmed.isEmpty == false, trimmed.allSatisfy({ $0 == "-" }) else { return false }
        }
        return true
    }

    private static func lineKind(_ line: String, next: String?) -> LineKind {
        let stripped = stripIndent(line)
        if stripped.hasPrefix("```") { return .fence }
        if line.trimmingCharacters(in: CharacterSet(charactersIn: " \t")).isEmpty { return .blank }
        if headingMatch(line) != nil { return .heading }
        if isBullet(stripped) { return .bullet }
        if orderedMatch(stripped) != nil { return .ordered }
        if line.hasPrefix(">") { return .quote }
        if line.contains("|"), let next, next.contains("-"), isTableSeparator(next) { return .table }
        return .paragraph
    }

    static func tableCells(_ line: String) -> [String] {
        var body = line.trimmingCharacters(in: .whitespaces)
        if body.hasPrefix("|") { body.removeFirst() }
        if body.hasSuffix("|") && body.hasSuffix("\\|") == false { body.removeLast() }
        return body.split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
    }

    public static func parse(_ input: String) -> [SkeletonMarkdownBlock] {
        let normalized = input.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        func next(_ i: Int) -> String? { i + 1 < lines.count ? lines[i + 1] : nil }
        var blocks: [SkeletonMarkdownBlock] = []
        var i = 0
        while i < lines.count {
            let line = lines[i]
            let kind = lineKind(line, next: next(i))
            switch kind {
            case .blank:
                i += 1
            case .fence:
                let language = String(stripIndent(line).dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var body: [String] = []
                i += 1
                while i < lines.count && lines[i].trimmingCharacters(in: .whitespaces) != "```" { body.append(lines[i]); i += 1 }
                i += 1
                blocks.append(.code(language: language.isEmpty ? nil : language, text: body.joined(separator: "\n")))
            case .heading:
                let match = headingMatch(line)!
                blocks.append(.heading(level: match.level, parseInline(match.text.trimmingCharacters(in: .whitespaces))))
                i += 1
            case .bullet, .ordered:
                var items: [[SkeletonInlineRun]] = []
                var start: Int?
                while i < lines.count && lineKind(lines[i], next: next(i)) == kind {
                    let stripped = stripIndent(lines[i])
                    if kind == .bullet {
                        items.append(parseInline(String(stripped.dropFirst(2)).trimmingCharacters(in: .whitespaces)))
                    } else if let match = orderedMatch(stripped) {
                        if start == nil { start = match.number }
                        items.append(parseInline(match.text.trimmingCharacters(in: .whitespaces)))
                    }
                    i += 1
                }
                blocks.append(kind == .bullet ? .bulletList(items) : .orderedList(start: start ?? 1, items))
            case .quote:
                var body: [String] = []
                while i < lines.count && lineKind(lines[i], next: next(i)) == .quote {
                    var quoted = lines[i].dropFirst()
                    if quoted.first == " " { quoted = quoted.dropFirst() }
                    body.append(String(quoted))
                    i += 1
                }
                blocks.append(.quote(parseInline(body.joined(separator: "\n"))))
            case .table:
                let header = tableCells(line)
                i += 2
                var rows: [[[SkeletonInlineRun]]] = []
                while i < lines.count && lines[i].trimmingCharacters(in: .whitespaces).isEmpty == false && lines[i].contains("|") {
                    let cells = tableCells(lines[i])
                    rows.append(header.indices.map { parseInline($0 < cells.count ? cells[$0] : "") })
                    i += 1
                }
                blocks.append(.table(header: header.map(parseInline), rows: rows))
            case .paragraph:
                var body: [String] = []
                while i < lines.count && lineKind(lines[i], next: next(i)) == .paragraph { body.append(lines[i]); i += 1 }
                blocks.append(.paragraph(parseInline(body.joined(separator: "\n"))))
            }
        }
        return blocks
    }
}
