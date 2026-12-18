// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

/// Notebook operations on the vault (PDD notathvelv 2026-12-17, WP2–WP4):
/// folders, rename and move that keep `[[links]]` working, delete to a trash,
/// links that follow the text, unlinked mentions, daily note, export and import.
extension VaultCell {
    /// Kjetil approved a 30-day trash in G1 for the notebook PDD (2026-12-18).
    public static let trashRetentionDays = 30
    static let dayMs = 86_400_000

    static let notebookOperations = [
        "vault.note.rename", "vault.note.move", "vault.note.delete", "vault.note.restore",
        "vault.note.daily", "vault.mentions.unlinked", "vault.mentions.link",
        "vault.export", "vault.import"
    ]

    func setupNotebookKeys(owner: Identity) async {
        await registerNotebookContracts(requester: owner)
        let handlers: [(String, (VaultCell, ValueType) -> ValueType)] = [
            ("vault.note.rename", { $0.handleRename(value: $1) }),
            ("vault.note.move", { $0.handleMove(value: $1) }),
            ("vault.note.delete", { $0.handleDelete(value: $1) }),
            ("vault.note.restore", { $0.handleRestore(value: $1) }),
            ("vault.note.daily", { $0.handleDaily(value: $1) }),
            ("vault.mentions.unlinked", { $0.handleUnlinkedMentions(value: $1) }),
            ("vault.mentions.link", { $0.handleLinkMention(value: $1) }),
            ("vault.export", { $0.handleExport(value: $1) }),
            ("vault.import", { $0.handleImport(value: $1) })
        ]
        for (key, handler) in handlers {
            await addInterceptForSet(requester: owner, key: key) { [weak self] _, value, requester in
                guard let self else { return .string("failure") }
                guard await self.validateAccess("-w--", at: "vault", for: requester) else { return .string("denied") }
                return handler(self, value)
            }
        }
    }

    // MARK: Links that follow the text

    /// Index from lookup key (title, `path/title`) to note id. With two notes of the
    /// same title, a reference from the same folder wins, then the lowest id.
    private func resolve(_ target: String, from source: VaultNoteRecord) -> String? {
        let wanted = VaultNoteText.key(target)
        let candidates = notesByID.values.filter { note in
            VaultNoteText.keys(title: note.title, path: note.path ?? "").contains(wanted)
        }
        if candidates.count <= 1 { return candidates.first?.id }
        let sourceFolder = VaultNoteText.normalizedPath(source.path)
        if let local = candidates.filter({ VaultNoteText.normalizedPath($0.path) == sourceFolder }).min(by: { $0.id < $1.id }) {
            return local.id
        }
        return candidates.min(by: { $0.id < $1.id })?.id
    }

    /// Rebuilds every `wiki` link from the notes' text. Links of other kinds
    /// (`related`, `workbench`, …) are never touched. Returns true if anything changed.
    @discardableResult
    func resyncWikiLinks(now: Int) -> Bool {
        var desired: [String: VaultLinkRecord] = [:]
        for note in notesByID.values {
            for reference in VaultNoteText.wikiReferences(in: note.content) {
                let link: VaultLinkRecord
                if let external = VaultNoteText.externalTarget(reference.target) {
                    link = VaultLinkRecord(fromNoteID: note.id, toNoteID: "", relationship: "wiki", createdAtEpochMs: now,
                                           toRef: VaultNoteText.workbenchPrefix + external)
                } else if let targetID = resolve(reference.target, from: note), targetID != note.id {
                    link = VaultLinkRecord(fromNoteID: note.id, toNoteID: targetID, relationship: "wiki", createdAtEpochMs: now)
                } else {
                    continue
                }
                desired[linkKey(for: link)] = link
            }
        }
        var changed = false
        for (key, link) in linksByKey where link.relationship == "wiki" && desired[key] == nil {
            linksByKey.removeValue(forKey: key)
            changed = true
        }
        for (key, link) in desired where linksByKey[key] == nil {
            linksByKey[key] = link
            ideaRetention.protect(id: link.fromNoteID, reference: "vault-link:\(key)")
            if !link.isExternal { ideaRetention.protect(id: link.toNoteID, reference: "vault-link:\(key)") }
            changed = true
        }
        return changed
    }

    /// `[[…]]` targets in the vault that match no note, per note id.
    func unresolvedReferences() -> [String: [String]] {
        var result: [String: [String]] = [:]
        for note in notesByID.values {
            let missing = VaultNoteText.wikiReferences(in: note.content)
                .filter { VaultNoteText.externalTarget($0.target) == nil && resolve($0.target, from: note) == nil }
                .map(\.target)
            if !missing.isEmpty { result[note.id] = Array(Set(missing)).sorted() }
        }
        return result
    }

    func purgeExpiredTrash(now: Int) {
        for (id, entry) in trashByID where entry.purgeAtEpochMs <= now {
            trashByID.removeValue(forKey: id)
        }
    }

    // MARK: Rename and move

    private func handleRename(value: ValueType) -> ValueType {
        storageLock.lock(); defer { storageLock.unlock() }
        let operation = "vault.note.rename"
        guard case .object(let payload) = value, let id = parseNoteID(from: value), var note = notesByID[id] else {
            return notFound(operation)
        }
        let newTitle = (VaultCellCodec.string(from: payload["title"]) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newTitle.isEmpty else {
            return validationError(operation: operation, message: "title is required",
                                   fieldErrors: [VaultFieldError(field: "title", code: "missing", message: "title is required")])
        }
        let now = currentEpochMs()
        let oldKeys = Set(VaultNoteText.keys(title: note.title, path: note.path ?? ""))
        note.title = newTitle
        note.updatedAtEpochMs = max(now, note.updatedAtEpochMs + 1)
        notesByID[id] = note
        let rewritten = rewriteReferences(oldKeys: oldKeys, newTarget: newTitle, now: now)
        return finishMutation(operation: operation, note: notesByID[id] ?? note, now: now, extra: ["rewrittenNoteIDs": .list(rewritten.map(ValueType.string))])
    }

    private func handleMove(value: ValueType) -> ValueType {
        storageLock.lock(); defer { storageLock.unlock() }
        let operation = "vault.note.move"
        guard case .object(let payload) = value, let id = parseNoteID(from: value), var note = notesByID[id] else {
            return notFound(operation)
        }
        let now = currentEpochMs()
        let oldPath = VaultNoteText.normalizedPath(note.path)
        let newPath = VaultNoteText.normalizedPath(VaultCellCodec.string(from: payload["path"]))
        var rewritten: [String] = []
        if oldPath != newPath {
            note.path = newPath.isEmpty ? nil : newPath
            note.updatedAtEpochMs = max(now, note.updatedAtEpochMs + 1)
            notesByID[id] = note
            // Only folder-qualified references (`[[old/Title]]`) need new text.
            if !oldPath.isEmpty {
                let qualified: Set<String> = [VaultNoteText.key("\(oldPath)/\(note.title)")]
                rewritten = rewriteReferences(oldKeys: qualified, newTarget: newPath.isEmpty ? note.title : "\(newPath)/\(note.title)", now: now)
            }
        }
        return finishMutation(operation: operation, note: notesByID[id] ?? note, now: now, extra: ["rewrittenNoteIDs": .list(rewritten.map(ValueType.string))])
    }

    private func rewriteReferences(oldKeys: Set<String>, newTarget: String, now: Int) -> [String] {
        var rewritten: [String] = []
        for (noteID, other) in notesByID {
            let updated = VaultNoteText.rewritingReferences(in: other.content, oldKeys: oldKeys, newTarget: newTarget)
            guard updated != other.content else { continue }
            var changed = other
            changed.content = updated
            changed.updatedAtEpochMs = max(now, other.updatedAtEpochMs + 1)
            notesByID[noteID] = changed
            rewritten.append(noteID)
        }
        return rewritten.sorted()
    }

    // MARK: Trash

    private func handleDelete(value: ValueType) -> ValueType {
        storageLock.lock(); defer { storageLock.unlock() }
        let operation = "vault.note.delete"
        guard let id = parseNoteID(from: value), let note = notesByID[id] else { return notFound(operation) }
        let now = currentEpochMs()
        let touching = linksByKey.filter { $0.value.fromNoteID == id || $0.value.toNoteID == id }
        for key in touching.keys { linksByKey.removeValue(forKey: key) }
        notesByID.removeValue(forKey: id)
        let entry = VaultTrashedNote(note: note, links: touching.values.sorted { linkKey(for: $0) < linkKey(for: $1) },
                                     deletedAtEpochMs: now, purgeAtEpochMs: now + Self.trashRetentionDays * Self.dayMs)
        trashByID[id] = entry
        purgeExpiredTrash(now: now)
        resyncWikiLinks(now: now)
        let encoded = (try? VaultCellCodec.encode(entry)) ?? .null
        let version = advanceStateVersion(now: now)
        emitMutationEvent(operation: operation, recordKind: "note", recordID: id, result: encoded,
                          stateVersion: version, emittedAtEpochMs: updatedAtEpochMs)
        return VaultCellCodec.success(operation: operation, payload: encoded)
    }

    private func handleRestore(value: ValueType) -> ValueType {
        storageLock.lock(); defer { storageLock.unlock() }
        let operation = "vault.note.restore"
        let now = currentEpochMs()
        purgeExpiredTrash(now: now)
        guard let id = parseNoteID(from: value), let entry = trashByID[id] else { return notFound(operation) }
        guard notesByID[id] == nil else {
            return VaultCellCodec.error(VaultCellErrorPayload(operation: operation, code: "conflict",
                message: "A note with this id exists again", fieldErrors: [VaultFieldError(field: "id", code: "duplicate", message: "id is in use")]))
        }
        trashByID.removeValue(forKey: id)
        notesByID[id] = entry.note
        for link in entry.links where link.relationship != "wiki" {
            let otherEnd = link.fromNoteID == id ? link.toNoteID : link.fromNoteID
            if link.isExternal || notesByID[otherEnd] != nil { linksByKey[linkKey(for: link)] = link }
        }
        resyncWikiLinks(now: now)
        return finishMutation(operation: operation, note: entry.note, now: now, extra: [:])
    }

    // MARK: Daily note

    private func handleDaily(value: ValueType) -> ValueType {
        storageLock.lock(); defer { storageLock.unlock() }
        let operation = "vault.note.daily"
        var payload: Object = [:]
        if case .object(let object) = value { payload = object }
        let now = currentEpochMs()
        let date = VaultCellCodec.string(from: payload["date"]).flatMap { Self.isISODate($0) ? $0 : nil } ?? Self.isoDate(epochMs: now)
        let id = "daily-\(date)"
        if let existing = notesByID[id] {
            return VaultCellCodec.success(operation: operation, payload: (try? VaultCellCodec.encode(existing)) ?? .null)
        }
        let prefix = (VaultCellCodec.string(from: payload["titlePrefix"]) ?? "").trimmingCharacters(in: .whitespaces)
        let folder = VaultNoteText.normalizedPath(VaultCellCodec.string(from: payload["path"]))
        var tags: [String] = []
        if case .list(let raw)? = payload["tags"] { tags = raw.compactMap { VaultCellCodec.string(from: $0) } }
        let draft = VaultNoteRecord(id: id, title: prefix.isEmpty ? date : "\(prefix) \(date)",
                                    content: VaultCellCodec.string(from: payload["content"]) ?? "",
                                    tags: tags, createdAtEpochMs: now, updatedAtEpochMs: now, path: folder)
        if trashByID[id] != nil {
            return VaultCellCodec.error(VaultCellErrorPayload(operation: operation, code: "in_trash",
                message: "Today's note is in the trash; restore it instead", fieldErrors: [VaultFieldError(field: "id", code: "in_trash", message: id)]))
        }
        notesByID[id] = normalize(note: draft, now: now)
        resyncWikiLinks(now: now)
        return finishMutation(operation: operation, note: notesByID[id] ?? draft, now: now, extra: [:])
    }

    static func isISODate(_ text: String) -> Bool {
        let parts = text.split(separator: "-")
        return parts.count == 3 && parts[0].count == 4 && parts[1].count == 2 && parts[2].count == 2 && parts.allSatisfy { $0.allSatisfy(\.isNumber) }
    }

    static func isoDate(epochMs: Int) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
        let c = calendar.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: Double(epochMs) / 1000))
        return String(format: "%04d-%02d-%02d", c.year ?? 1970, c.month ?? 1, c.day ?? 1)
    }

    // MARK: Mentions

    private func handleUnlinkedMentions(value: ValueType) -> ValueType {
        storageLock.lock(); defer { storageLock.unlock() }
        let operation = "vault.mentions.unlinked"
        guard let id = parseNoteID(from: value), let target = notesByID[id] else { return notFound(operation) }
        let linkedFrom = Set(linksByKey.values.filter { $0.toNoteID == id }.map(\.fromNoteID))
        let rows: [ValueType] = notesByID.values
            .filter { $0.id != id && !linkedFrom.contains($0.id) }
            .sorted { ($0.title, $0.id) < ($1.title, $1.id) }
            .compactMap { note in
                guard let snippet = VaultNoteText.mentionSnippet(of: target.title, in: note.content) else { return nil }
                return .object(["id": .string(note.id), "title": .string(note.title), "snippet": .string(snippet)])
            }
        return VaultCellCodec.success(operation: operation, payload: .object([
            "id": .string(id), "count": .integer(rows.count), "mentions": .list(rows)
        ]))
    }

    /// `{id: <target note>, fromID: <note that mentions it>}`: links the first mention.
    private func handleLinkMention(value: ValueType) -> ValueType {
        storageLock.lock(); defer { storageLock.unlock() }
        let operation = "vault.mentions.link"
        guard case .object(let payload) = value, let id = parseNoteID(from: value), let target = notesByID[id],
              let fromID = VaultCellCodec.string(from: payload["fromID"]), var source = notesByID[fromID] else {
            return notFound(operation)
        }
        guard let updated = VaultNoteText.linkingFirstMention(of: target.title, in: source.content) else {
            return VaultCellCodec.error(VaultCellErrorPayload(operation: operation, code: "not_found",
                message: "The note no longer mentions this title", fieldErrors: [VaultFieldError(field: "fromID", code: "no_mention", message: fromID)]))
        }
        let now = currentEpochMs()
        source.content = updated
        source.updatedAtEpochMs = max(now, source.updatedAtEpochMs + 1)
        notesByID[fromID] = source
        resyncWikiLinks(now: now)
        return finishMutation(operation: operation, note: source, now: now, extra: [:])
    }

    // MARK: Export and import

    private func handleExport(value: ValueType) -> ValueType {
        storageLock.lock(); defer { storageLock.unlock() }
        let operation = "vault.export"
        var payload: Object = [:]
        if case .object(let object) = value { payload = object }
        var notes = Array(notesByID.values)
        if let raw = VaultCellCodec.string(from: payload["path"]) {
            let folder = VaultNoteText.normalizedPath(raw)
            if !folder.isEmpty {
                notes.removeAll { note in
                    let notePath = VaultNoteText.normalizedPath(note.path)
                    return notePath != folder && !notePath.hasPrefix(folder + "/")
                }
            }
        }
        let files = VaultArchive.exportFiles(notes: notes)
        let zip = VaultArchive.zip(files, modified: Date(timeIntervalSince1970: Double(currentEpochMs()) / 1000))
        let fileName = VaultArchive.safeFileName(VaultCellCodec.string(from: payload["fileName"]) ?? "vault") + ".zip"
        return VaultCellCodec.success(operation: operation, payload: .object([
            "fileName": .string(fileName),
            "mimeType": .string("application/zip"),
            "base64": .string(zip.base64EncodedString()),
            "byteCount": .integer(zip.count),
            "noteCount": .integer(files.count),
            "files": .list(files.map { .object(["path": .string($0.path)]) })
        ]))
    }

    /// `{files: [{path, content}]}` and/or `{archiveBase64: <zip>}` (stored or DEFLATE, e.g. a
    /// zipped Obsidian vault). A file with front-matter `id` updates that note;
    /// otherwise a note with the same folder and title is updated; otherwise a new note.
    private func handleImport(value: ValueType) -> ValueType {
        storageLock.lock(); defer { storageLock.unlock() }
        let operation = "vault.import"
        guard case .object(let payload) = value else {
            return validationError(operation: operation, message: "Expected files or archiveBase64",
                                   fieldErrors: [VaultFieldError(field: "files", code: "missing", message: "Expected a list of {path, content} or a zip in archiveBase64")])
        }
        var rawFiles: [ValueType] = []
        if case .list(let list)? = payload["files"] { rawFiles = list }
        if let archive = VaultCellCodec.string(from: payload["archiveBase64"]) {
            guard let data = Data(base64Encoded: archive), let files = VaultArchive.unzip(data) else {
                return validationError(operation: operation, message: "The zip file could not be read",
                                       fieldErrors: [VaultFieldError(field: "archiveBase64", code: "unreadable_archive", message: "Not a zip file Hvelv can read")])
            }
            rawFiles += files.map { .object(["path": .string($0.path), "content": .string($0.content)]) }
        }
        guard !rawFiles.isEmpty || payload["files"] != nil else {
            return validationError(operation: operation, message: "Expected files or archiveBase64",
                                   fieldErrors: [VaultFieldError(field: "files", code: "missing", message: "Expected a list of {path, content} or a zip in archiveBase64")])
        }
        let now = currentEpochMs()
        var created: [String] = [], updated: [String] = []
        var issues: [ValueType] = []
        for raw in rawFiles {
            guard case .object(let object) = raw, let path = VaultCellCodec.string(from: object["path"]) else { continue }
            let file = VaultArchive.File(path: path, content: VaultCellCodec.string(from: object["content"]) ?? "")
            guard let imported = VaultArchive.importedNote(from: file) else {
                issues.append(.object(["path": .string(path), "code": .string("not_markdown"),
                                       "message": .string("Only Markdown notes are imported; the file was left out.")]))
                continue
            }
            // A file that names its id is that note; only files without an id are matched by folder and title.
            let byID = imported.id.flatMap { notesByID[$0] }
            let byTitle = imported.id != nil ? nil : notesByID.values.first {
                VaultNoteText.normalizedPath($0.path) == imported.path && VaultNoteText.key($0.title) == VaultNoteText.key(imported.title)
            }
            if var existing = byID ?? byTitle {
                existing.title = imported.title
                existing.content = imported.content
                existing.tags = imported.tags
                existing.path = imported.path.isEmpty ? nil : imported.path
                existing.updatedAtEpochMs = max(now, existing.updatedAtEpochMs + 1)
                notesByID[existing.id] = normalize(note: existing, now: now)
                updated.append(existing.id)
            } else {
                var id = imported.id ?? UUID().uuidString.lowercased()
                if notesByID[id] != nil || trashByID[id] != nil || ideaRetention.deletedIDs.contains(id) { id = UUID().uuidString.lowercased() }
                let note = VaultNoteRecord(id: id, title: imported.title, content: imported.content, tags: imported.tags,
                                           createdAtEpochMs: now, updatedAtEpochMs: now, path: imported.path)
                notesByID[id] = normalize(note: note, now: now)
                created.append(id)
            }
        }
        resyncWikiLinks(now: now)
        let touched = Set(created + updated)
        for (noteID, targets) in unresolvedReferences() where touched.contains(noteID) {
            for target in targets {
                issues.append(.object(["noteID": .string(noteID), "target": .string(target), "code": .string("unresolved_link"),
                                       "message": .string("The link points to a note that is not in the vault.")]))
            }
        }
        let result: ValueType = .object([
            "created": .integer(created.count), "updated": .integer(updated.count),
            "createdIDs": .list(created.sorted().map(ValueType.string)), "updatedIDs": .list(updated.sorted().map(ValueType.string)),
            "linkCount": .integer(linksByKey.values.filter { touched.contains($0.fromNoteID) }.count),
            "issues": .list(issues)
        ])
        if !touched.isEmpty {
            let version = advanceStateVersion(now: now)
            emitMutationEvent(operation: operation, recordKind: "import", recordID: "import", result: result,
                              stateVersion: version, emittedAtEpochMs: updatedAtEpochMs)
        }
        return VaultCellCodec.success(operation: operation, payload: result)
    }

    // MARK: Shared helpers

    private func notFound(_ operation: String) -> ValueType {
        VaultCellCodec.error(VaultCellErrorPayload(operation: operation, code: "not_found", message: "Note not found",
            fieldErrors: [VaultFieldError(field: "id", code: "not_found", message: "No note exists with this id")]))
    }

    private func finishMutation(operation: String, note: VaultNoteRecord, now: Int, extra: Object) -> ValueType {
        purgeExpiredTrash(now: now)
        resyncWikiLinks(now: now)
        let current = notesByID[note.id] ?? note
        guard case .object(var encoded)? = try? VaultCellCodec.encode(current) else {
            return VaultCellCodec.error(VaultCellErrorPayload(operation: operation, code: "encoding_failed", message: "Failed to encode note response"))
        }
        let version = advanceStateVersion(now: max(now, current.updatedAtEpochMs))
        emitMutationEvent(operation: operation, recordKind: "note", recordID: current.id, result: .object(encoded),
                          stateVersion: version, emittedAtEpochMs: updatedAtEpochMs)
        for (key, value) in extra { encoded[key] = value }
        return VaultCellCodec.success(operation: operation, payload: .object(encoded))
    }

    // MARK: Contracts

    static func trashedNoteSchema() -> ValueType {
        ExploreContract.objectSchema(properties: [
            "note": noteRecordSchema(),
            "links": ExploreContract.listSchema(item: linkRecordSchema()),
            "deletedAtEpochMs": ExploreContract.schema(type: "integer"),
            "purgeAtEpochMs": ExploreContract.schema(type: "integer")
        ], requiredKeys: ["note", "links", "deletedAtEpochMs", "purgeAtEpochMs"], description: "A deleted note in the trash.")
    }

    private func registerNotebookContracts(requester: Identity) async {
        let string = ExploreContract.schema(type: "string")
        let note = Self.noteRecordSchema()
        func envelope(_ operation: String, _ result: ValueType) -> ValueType {
            ExploreContract.oneOfSchema(options: [Self.successEnvelopeSchema(operation: operation, result: result), Self.errorSchema(operation: operation)])
        }
        let noteWithRewrites = ExploreContract.objectSchema(properties: [
            "id": string, "title": string, "content": string, "path": string,
            "rewrittenNoteIDs": ExploreContract.listSchema(item: string)
        ], requiredKeys: ["id", "title", "content"], description: "The note after the change, and the notes whose `[[links]]` were rewritten.")
        let specs: [(String, ValueType, ValueType, String)] = [
            ("vault.note.rename", ExploreContract.objectSchema(properties: ["id": string, "title": string], requiredKeys: ["id", "title"]),
             envelope("vault.note.rename", noteWithRewrites),
             "Gives a note a new title and rewrites every `[[old title]]` in the vault to the new one, keeping headings and aliases."),
            ("vault.note.move", ExploreContract.objectSchema(properties: ["id": string, "path": string], requiredKeys: ["id", "path"]),
             envelope("vault.note.move", noteWithRewrites),
             "Moves a note to a folder (`/`-separated; empty = top). Folder-qualified links are rewritten."),
            ("vault.note.delete", Self.noteIdentifierSchema(), envelope("vault.note.delete", Self.trashedNoteSchema()),
             "Moves a note and its links to the trash for \(Self.trashRetentionDays) days. Links from other notes' text stop resolving until it is restored."),
            ("vault.note.restore", Self.noteIdentifierSchema(), envelope("vault.note.restore", note),
             "Brings a note back from the trash with its hand-made links; text links are rebuilt from the text."),
            ("vault.note.daily", ExploreContract.objectSchema(properties: [
                "date": ExploreContract.schema(type: "string", description: "YYYY-MM-DD in the user's time zone; default today UTC."),
                "titlePrefix": string, "path": string, "content": string, "tags": ExploreContract.listSchema(item: string)]),
             envelope("vault.note.daily", note), "Opens the note for a day, creating it the first time (id `daily-<date>`)."),
            ("vault.mentions.unlinked", Self.noteIdentifierSchema(), envelope("vault.mentions.unlinked", ExploreContract.objectSchema(properties: [
                "id": string, "count": ExploreContract.schema(type: "integer"),
                "mentions": ExploreContract.listSchema(item: ExploreContract.objectSchema(properties: ["id": string, "title": string, "snippet": string]))])),
             "Notes that mention this note's title outside a link and do not link to it."),
            ("vault.mentions.link", ExploreContract.objectSchema(properties: ["id": string, "fromID": string], requiredKeys: ["id", "fromID"]),
             envelope("vault.mentions.link", note), "Turns the first mention of note `id` in note `fromID` into a `[[link]]`."),
            ("vault.export", ExploreContract.objectSchema(properties: ["path": string, "fileName": string]),
             envelope("vault.export", ExploreContract.objectSchema(properties: [
                "fileName": string, "mimeType": string, "base64": string,
                "byteCount": ExploreContract.schema(type: "integer"), "noteCount": ExploreContract.schema(type: "integer"),
                "files": ExploreContract.listSchema(item: ExploreContract.objectSchema(properties: ["path": string]))])),
             "The vault (or one folder) as a zip of Markdown files laid out as Obsidian reads them."),
            ("vault.import", ExploreContract.objectSchema(properties: [
                "files": ExploreContract.listSchema(item: ExploreContract.objectSchema(properties: ["path": string, "content": string], requiredKeys: ["path", "content"])),
                "archiveBase64": string],
                requiredKeys: []),
             envelope("vault.import", ExploreContract.objectSchema(properties: [
                "created": ExploreContract.schema(type: "integer"), "updated": ExploreContract.schema(type: "integer"),
                "createdIDs": ExploreContract.listSchema(item: string), "updatedIDs": ExploreContract.listSchema(item: string),
                "linkCount": ExploreContract.schema(type: "integer"), "issues": ExploreContract.listSchema()])),
             "Reads Markdown files (an Obsidian vault folder): folders, front-matter id and tags, inline #tags and [[links]]. Other files are reported, not imported.")
        ]
        for (key, input, returns, description) in specs {
            await registerExploreContract(requester: requester, key: key, method: .set, input: input, returns: returns,
                                          permissions: ["-w--"], required: false, description: .string(description))
        }
    }
}
