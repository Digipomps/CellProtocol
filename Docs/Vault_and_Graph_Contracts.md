# Vault And Graph Contracts (Sprint 1 / CP-01 + CP-02)

This document defines the first runtime contracts for vault notes/links and markdown graph indexing.

## Cell Contracts

### `cell:///Vault`
Operations are implemented as `set` keypaths unless explicitly marked as `get`.

1. `vault.note.create` (`set`)
- Input: `VaultNoteRecord` or `{ "note": VaultNoteRecord }`
- Output: `{ status, operation, result }` with created note

2. `vault.note.update` (`set`)
- Input: `VaultNoteRecord` or `{ "note": VaultNoteRecord }`
- Output: `{ status, operation, result }` with updated note

3. `vault.note.get` (`set`)
- Input: `"note-id"` or `{ "id": "note-id" }`
- Output: `{ status, operation, result }` with one note

4. `vault.note.list` (`set`)
- Input: `VaultQuery` or `{ "query": VaultQuery }`
- Output: `{ status, operation, result }`, where `result` contains:
  - `items`: note list
  - `count`
  - `total`
  - `offset`
  - `limit`

5. `vault.link.add` (`set`)
- Input: `VaultLinkRecord` or `{ "link": VaultLinkRecord }`
- Output: `{ status, operation, result }` with normalized link

6. `vault.links.forward` (`set`)
- Input: `"note-id"` or `{ "id": "note-id" }`
- Output: `{ status, operation, result }`, where `result.links` is links from source note

7. `vault.links.backlinks` (`set`)
- Input: `"note-id"` or `{ "id": "note-id" }`
- Output: `{ status, operation, result }`, where `result.links` is links pointing to target note

8. `vault.state` (`get`)
- Output: operational metadata and counts, plus `trash` (deleted notes still restorable)

### Notebook operations on `cell:///Vault` (2026-12-18)

Added for the students' notebook (PDD notathvelv, CellProtocolDocuments `Deliverables/PDD_notathvelv_2026-12-17`). All are `set` with `-w--` on `vault`, emit `vault.mutation` and advance `stateVersion`, except the two read-only ones (`vault.mentions.unlinked`, `vault.export`).

- **Links follow the text.** After every create, update, rename, move, delete, restore and import, all `wiki` links are rebuilt from the notes' text: `[[Title]]`, `[[Title|alias]]`, `[[Title#heading]]` and `[[folder/Title]]` resolve case-insensitively by title or `path/title` (same folder wins on a tie, then the lowest id). A reference to a note that does not exist makes no link. `[[wb:<id>]]` makes an external `wiki` link with `toRef: "wb:<id>"`. Links of any other relationship (`related`, `workbench`, …) are never touched by the text.
- `vault.note.rename` `{id, title}` → the note plus `rewrittenNoteIDs`: every `[[old title]]` in the vault is rewritten, keeping heading and alias.
- `vault.note.move` `{id, path}` → the note in its new folder (`/`-separated, empty = top). Only folder-qualified links (`[[old/Title]]`) need rewriting.
- `vault.note.delete` `{id}` → `VaultTrashedNote {note, links, deletedAtEpochMs, purgeAtEpochMs}`. The note and every link touching it leave the graph for 30 days (`VaultCell.trashRetentionDays`, approved by Kjetil in G1 2026-12-18); an id in the trash cannot be reused. Expired entries are purged on the next mutation.
- `vault.note.restore` `{id}` → the note back, with its hand-made links whose other end still exists; text links are rebuilt.
- `vault.note.daily` `{date?, titlePrefix?, path?, content?, tags?}` → the day's note (`id` `daily-<YYYY-MM-DD>`), created the first time. The client passes the date in the user's time zone.
- `vault.mentions.unlinked` `{id}` → `{mentions: [{id, title, snippet}]}`: notes that mention the title as a whole phrase outside a link and do not link to it.
- `vault.mentions.link` `{id, fromID}` → turns the first such mention in `fromID` into `[[Title]]` (or `[[Title|wording]]` when the case differs).
- `vault.export` `{path?, fileName?}` → `{fileName, mimeType: application/zip, base64, byteCount, noteCount, files}`: an uncompressed zip with `<folder>/<Title>.md`, front matter `id`, `tags` and (only when the file name cannot carry it) `title`.
- `vault.import` `{files: [{path, content}]}` and/or `{archiveBase64}` (a zip, stored or DEFLATE, as Finder, Windows and Obsidian write it; read by `VaultArchive.unzip` with the pure-Swift `VaultInflate`, so it works on Linux too; folders, `__MACOSX/`, `.obsidian/`, dot files and a shared top folder are dropped; an unreadable zip gives `unreadable_archive`) → `{created, updated, createdIDs, updatedIDs, linkCount, issues}`. Markdown files only (others are reported as `not_markdown`); front-matter `id` selects the note, otherwise folder + title; unknown front-matter keys stay at the top of the body; unresolved links are reported as `unresolved_link`.
- `vault.note.list` also takes `path` and `includeSubfolders`; `tags` matches front-matter tags and inline `#tags` in the text.

Pure rules live in `VaultNoteText` and `VaultArchive` so Python and Go can mirror them against the same fixtures.

### `cell:///GraphIndex`
Operations are implemented as `set` keypaths unless explicitly marked as `get`.

1. `graph.reindex` (`set`)
- Input: `{ "notes": [ { "id": "...", "content": "..." } ] }`
- Behavior: rebuilds outgoing/incoming index from `[[wikilinks]]`
- Output: `{ status, operation, result }` with node/edge counts

2. `graph.outgoing` (`set`)
- Input: `"node-id"` or `{ "id": "node-id" }`
- Output: ordered linked node IDs

3. `graph.incoming` (`set`)
- Input: `"node-id"` or `{ "id": "node-id" }`
- Output: ordered backlink node IDs

4. `graph.neighbors` (`set`)
- Input: `"node-id"` or `{ "id": "node-id" }`
- Output: union of incoming/outgoing node IDs

5. `graph.state` (`get`)
- Output: operational metadata and counts

## Canonical Data Schemas

### `VaultNoteRecord`
- `id: String` (required)
- `slug: String?`
- `title: String` (required)
- `content: String`
- `tags: [String]`
- `createdAtEpochMs: Int`
- `updatedAtEpochMs: Int`
- `path: String?` folder, `/`-separated; absent = top of the vault

### `VaultLinkRecord`
- `fromNoteID: String`
- `toNoteID: String` (empty for an external link)
- `relationship: String` (default: `wiki`)
- `createdAtEpochMs: Int`
- `toRef: String?` target outside the vault, e.g. `wb:HD-0741`

### `VaultQuery`
- `ids: [String]?`
- `text: String?`
- `tags: [String]?`
- `limit: Int?` (clamped)
- `offset: Int?` (clamped)
- `sortBy: VaultSortBy?` (`id`, `title`, `createdAt`, `updatedAt`)
- `descending: Bool?`
- `path: String?`, `includeSubfolders: Bool?`

## Error Contract

Validation failures return structured errors:

```json
{
  "status": "error",
  "operation": "vault.note.create",
  "code": "validation_error",
  "message": "Validation failed for note create",
  "field_errors": [
    { "field": "title", "code": "missing", "message": "title is required" }
  ]
}
```

Notes:
- `code` is machine-readable (`validation_error`, `not_found`, `encoding_failed`, ...).
- `field_errors` is always present for validation-style failures.

Last verified against code: 2026-12-18.
