// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

/// Moving a vault in and out as Markdown files laid out the way Obsidian reads them:
/// `<folder>/<Title>.md`, tags and id in YAML front matter, links as `[[Title]]`.
public enum VaultArchive {
    public struct File: Codable, Equatable {
        public var path: String
        public var content: String
        public init(path: String, content: String) {
            self.path = path
            self.content = content
        }
    }

    /// A note read from a Markdown file, before it is matched against the vault.
    public struct ImportedNote: Equatable {
        public var id: String?
        public var title: String
        public var path: String
        public var content: String
        public var tags: [String]
    }

    // MARK: Export

    /// Characters macOS, Windows or Obsidian refuse in a file name.
    public static func safeFileName(_ title: String) -> String {
        let forbidden = Set("/\\:*?\"<>|#^[]")
        let cleaned = String(title.map { forbidden.contains($0) ? "-" : $0 }).trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Uten tittel" : cleaned
    }

    /// `title:` is written only when the file name cannot carry the title (forbidden characters, duplicates).
    public static func markdown(for note: VaultNoteRecord, fileTitle: String? = nil) -> String {
        var lines = ["---", "id: \(yamlScalar(note.id))"]
        if let fileTitle, fileTitle != note.title { lines.append("title: \(yamlScalar(note.title))") }
        if !note.tags.isEmpty {
            lines.append("tags: [\(note.tags.map(yamlScalar).joined(separator: ", "))]")
        }
        lines.append("---")
        return lines.joined(separator: "\n") + "\n" + note.content
    }

    /// One file per note. Two notes with the same title in the same folder get ` (2)`, ` (3)`…
    public static func exportFiles(notes: [VaultNoteRecord]) -> [File] {
        var used: Set<String> = []
        var files: [File] = []
        for note in notes.sorted(by: { ($0.path ?? "", $0.title, $0.id) < ($1.path ?? "", $1.title, $1.id) }) {
            let folder = VaultNoteText.normalizedPath(note.path)
            let base = safeFileName(note.title)
            var name = base
            var counter = 2
            while used.contains(VaultNoteText.key(folder.isEmpty ? name : "\(folder)/\(name)")) {
                name = "\(base) (\(counter))"
                counter += 1
            }
            let relative = folder.isEmpty ? "\(name).md" : "\(folder)/\(name).md"
            used.insert(VaultNoteText.key(folder.isEmpty ? name : "\(folder)/\(name)"))
            files.append(File(path: relative, content: markdown(for: note, fileTitle: name)))
        }
        return files
    }

    // MARK: Import

    /// Reads one uploaded file. Non-Markdown files return nil (attachments come later).
    public static func importedNote(from file: File) -> ImportedNote? {
        let path = VaultNoteText.normalizedPath(file.path)
        guard path.lowercased().hasSuffix(".md") else { return nil }
        var components = path.split(separator: "/").map(String.init)
        let fileName = components.removeLast()
        let fileTitle = String(fileName.dropLast(3)).trimmingCharacters(in: .whitespaces)
        let (front, body) = splitFrontMatter(file.content)
        let title = (front.title ?? fileTitle).trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty else { return nil }
        // Inline `#tags` stay in the text; the vault matches them when filtering by tag.
        let tags = front.tags
        let uniqueTags = Array(Set(tags.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })).sorted()
        return ImportedNote(id: front.id, title: title, path: components.joined(separator: "/"), content: body, tags: uniqueTags)
    }

    /// Minimal YAML front matter: `id:` and `tags:` as `[a, b]`, `a, b` or a `- a` list.
    /// Other keys (Obsidian properties) stay as front matter at the top of the body, so nothing is lost.
    static func splitFrontMatter(_ content: String) -> (front: (id: String?, title: String?, tags: [String]), body: String) {
        let normalized = content.replacingOccurrences(of: "\r\n", with: "\n")
        guard normalized.hasPrefix("---\n") else { return ((nil, nil, []), normalized) }
        let rest = normalized.dropFirst(4)
        guard let endRange = rest.range(of: "\n---\n") ?? (rest.hasSuffix("\n---") ? rest.range(of: "\n---", options: .backwards) : nil) else {
            return ((nil, nil, []), normalized)
        }
        let yaml = rest[rest.startIndex..<endRange.lowerBound]
        var body = String(rest[endRange.upperBound...])
        var id: String?
        var title: String?
        var tags: [String] = []
        var kept: [String] = []
        var inTagList = false
        for rawLine in yaml.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if inTagList, trimmed.hasPrefix("- ") {
                tags.append(unquote(String(trimmed.dropFirst(2))))
                continue
            }
            inTagList = false
            if trimmed.lowercased().hasPrefix("id:") {
                let value = unquoteYAML(String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces))
                id = value.isEmpty ? nil : value
            } else if trimmed.lowercased().hasPrefix("title:") {
                let value = unquoteYAML(String(trimmed.dropFirst(6)).trimmingCharacters(in: .whitespaces))
                title = value.isEmpty ? nil : value
            } else if trimmed.lowercased().hasPrefix("tags:") {
                let value = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                if value.isEmpty {
                    inTagList = true
                } else {
                    let inner = value.hasPrefix("[") && value.hasSuffix("]") ? String(value.dropFirst().dropLast()) : value
                    tags.append(contentsOf: inner.split(separator: ",").map { unquote(String($0).trimmingCharacters(in: .whitespaces)) })
                }
            } else if !trimmed.isEmpty {
                kept.append(line)
            }
        }
        if !kept.isEmpty {
            body = "---\n" + kept.joined(separator: "\n") + "\n---\n" + body
        }
        return ((id, title, tags.map { $0.hasPrefix("#") ? String($0.dropFirst()) : $0 }.filter { !$0.isEmpty }), body)
    }

    private static func unquote(_ value: String) -> String {
        var v = value
        if v.count >= 2, (v.hasPrefix("\"") && v.hasSuffix("\"")) || (v.hasPrefix("'") && v.hasSuffix("'")) {
            v = String(v.dropFirst().dropLast())
        }
        return v
    }

    /// Undoes `yamlScalar`: strips quotes and the `\\` / `\"` escapes inside double quotes.
    private static func unquoteYAML(_ value: String) -> String {
        guard value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") else { return unquote(value) }
        var output = ""
        var escaped = false
        for character in value.dropFirst().dropLast() {
            if escaped { output.append(character); escaped = false } else if character == "\\" { escaped = true } else { output.append(character) }
        }
        return output
    }

    private static func yamlScalar(_ value: String) -> String {
        let needsQuotes = value.isEmpty || value.contains(where: { ":#[]{},\"'&*!|>%@`".contains($0) }) || value.hasPrefix(" ") || value.hasSuffix(" ")
        guard needsQuotes else { return value }
        return "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    // MARK: Zip (stored, no compression)

    /// A zip archive with every file stored uncompressed. Readable by Finder,
    /// Windows Explorer, `unzip` and Obsidian's import; no compression library needed.
    public static func zip(_ files: [File], modified: Date = Date(timeIntervalSince1970: 0)) -> Data {
        let (dosTime, dosDate) = dosDateTime(modified)
        var archive = Data()
        var central = Data()
        for file in files {
            let name = Data(file.path.utf8)
            let body = Data(file.content.utf8)
            let crc = crc32(body)
            let offset = UInt32(archive.count)
            // Local file header. Bit 11 = names are UTF-8.
            archive.append(le32(0x04034b50)); archive.append(le16(20)); archive.append(le16(0x0800)); archive.append(le16(0))
            archive.append(le16(dosTime)); archive.append(le16(dosDate))
            archive.append(le32(crc)); archive.append(le32(UInt32(body.count))); archive.append(le32(UInt32(body.count)))
            archive.append(le16(UInt16(name.count))); archive.append(le16(0))
            archive.append(name); archive.append(body)
            // Central directory entry.
            central.append(le32(0x02014b50)); central.append(le16(20)); central.append(le16(20)); central.append(le16(0x0800)); central.append(le16(0))
            central.append(le16(dosTime)); central.append(le16(dosDate))
            central.append(le32(crc)); central.append(le32(UInt32(body.count))); central.append(le32(UInt32(body.count)))
            central.append(le16(UInt16(name.count))); central.append(le16(0)); central.append(le16(0))
            central.append(le16(0)); central.append(le16(0)); central.append(le32(0)); central.append(le32(offset))
            central.append(name)
        }
        let centralOffset = UInt32(archive.count)
        archive.append(central)
        archive.append(le32(0x06054b50)); archive.append(le16(0)); archive.append(le16(0))
        archive.append(le16(UInt16(files.count))); archive.append(le16(UInt16(files.count)))
        archive.append(le32(UInt32(central.count))); archive.append(le32(centralOffset)); archive.append(le16(0))
        return archive
    }

    /// Reads back a zip written by `zip(_:)` (stored entries only). Used by tests and round trips.
    public static func unzipStored(_ data: Data) -> [File]? {
        var files: [File] = []
        var index = 0
        let bytes = [UInt8](data)
        func u16(_ at: Int) -> Int { Int(bytes[at]) | Int(bytes[at + 1]) << 8 }
        func u32(_ at: Int) -> Int { u16(at) | u16(at + 2) << 16 }
        while index + 30 <= bytes.count, u32(index) == 0x04034b50 {
            guard u16(index + 8) == 0 else { return nil }
            let size = u32(index + 18)
            let nameLength = u16(index + 26)
            let extraLength = u16(index + 28)
            let nameStart = index + 30
            let bodyStart = nameStart + nameLength + extraLength
            guard bodyStart + size <= bytes.count,
                  let name = String(bytes: bytes[nameStart..<(nameStart + nameLength)], encoding: .utf8),
                  let body = String(bytes: bytes[bodyStart..<(bodyStart + size)], encoding: .utf8) else { return nil }
            files.append(File(path: name, content: body))
            index = bodyStart + size
        }
        return files
    }

    /// Reads any ordinary zip (stored or DEFLATE, with or without data descriptors), as
    /// Finder, Windows Explorer and Obsidian write them, through the central directory.
    /// Folders, `__MACOSX/`, `.obsidian/`, `.trash/` and dot files are left out. When every
    /// entry sits under one top folder (a zipped vault folder), that folder is dropped.
    /// Entries that are not UTF-8 text come back with empty `content`; import reports them as not Markdown.
    public static func unzip(_ data: Data) -> [File]? {
        let bytes = [UInt8](data)
        func u16(_ at: Int) -> Int { Int(bytes[at]) | Int(bytes[at + 1]) << 8 }
        func u32(_ at: Int) -> Int { u16(at) | u16(at + 2) << 16 }
        guard bytes.count >= 22 else { return nil }
        var end = bytes.count - 22
        let lowest = max(0, bytes.count - 22 - 65_535)
        while end >= lowest, u32(end) != 0x06054b50 { end -= 1 }
        guard end >= lowest else { return nil }
        let entryCount = u16(end + 10)
        var at = u32(end + 16)
        var entries: [(name: String, body: Data)] = []
        for _ in 0..<entryCount {
            guard at + 46 <= bytes.count, u32(at) == 0x02014b50 else { return nil }
            let method = u16(at + 10)
            let compressedSize = u32(at + 20)
            let nameLength = u16(at + 28), extraLength = u16(at + 30), commentLength = u16(at + 32)
            let localOffset = u32(at + 42)
            guard at + 46 + nameLength <= bytes.count,
                  let name = String(bytes: bytes[(at + 46)..<(at + 46 + nameLength)], encoding: .utf8) else { return nil }
            at += 46 + nameLength + extraLength + commentLength
            guard localOffset + 30 <= bytes.count, u32(localOffset) == 0x04034b50 else { return nil }
            let bodyStart = localOffset + 30 + u16(localOffset + 26) + u16(localOffset + 28)
            guard bodyStart + compressedSize <= bytes.count else { return nil }
            let raw = Data(bytes[bodyStart..<(bodyStart + compressedSize)])
            let components = name.split(separator: "/").map(String.init)
            if name.hasSuffix("/") || components.contains(where: { $0.hasPrefix(".") || $0 == "__MACOSX" }) { continue }
            let body: Data
            switch method {
            case 0: body = raw
            case 8: guard let inflated = try? VaultInflate.inflate(raw) else { return nil }; body = inflated
            default: return nil
            }
            entries.append((name, body))
        }
        let tops = Set(entries.map { $0.name.split(separator: "/").first.map(String.init) ?? "" })
        let dropTop = tops.count == 1 && entries.allSatisfy { $0.name.contains("/") }
        return entries.map { entry in
            let path = dropTop ? String(entry.name.drop(while: { $0 != "/" }).dropFirst()) : entry.name
            return File(path: path, content: String(data: entry.body, encoding: .utf8) ?? "")
        }
    }

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1 }
        }
        return crc ^ 0xFFFF_FFFF
    }

    private static func dosDateTime(_ date: Date) -> (UInt16, UInt16) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year: Int = max((c.year ?? 1980) - 1980, 0)
        let hour: Int = c.hour ?? 0, minute: Int = c.minute ?? 0, second: Int = c.second ?? 0
        let month: Int = c.month ?? 1, dayOfMonth: Int = c.day ?? 1
        let time: Int = (hour << 11) | (minute << 5) | (second / 2)
        let date: Int = (year << 9) | (month << 5) | dayOfMonth
        return (UInt16(truncatingIfNeeded: time), UInt16(truncatingIfNeeded: date))
    }

    private static func le16(_ value: UInt16) -> Data { Data([UInt8(value & 0xFF), UInt8(value >> 8)]) }
    private static func le32(_ value: UInt32) -> Data {
        Data([UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF), UInt8((value >> 16) & 0xFF), UInt8(value >> 24)])
    }
}
