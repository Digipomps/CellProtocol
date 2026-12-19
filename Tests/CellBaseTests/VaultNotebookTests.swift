// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@testable import CellBase

/// PDD notathvelv (2026-12-17), derived tests test.hvelv.notat-livssyklus,
/// test.hvelv.lenker-folger-teksten, test.hvelv.tilbakelenker, test.hvelv.sok,
/// test.hvelv.dagens-og-maler and test.hvelv.rundtur (cell level).
final class VaultNotebookTests: XCTestCase {
    private var previousVault: IdentityVaultProtocol?
    private var owner: Identity!
    private var cell: VaultCell!

    override func setUp() async throws {
        previousVault = CellBase.defaultIdentityVault
        let vault = MockIdentityVault()
        CellBase.defaultIdentityVault = vault
        owner = await vault.identity(for: "private", makeNewIfNotFound: true)!
        cell = await VaultCell(owner: owner)
    }

    override func tearDown() async throws {
        CellBase.defaultIdentityVault = previousVault
    }

    // MARK: helpers

    @discardableResult
    private func call(_ key: String, _ value: ValueType) async throws -> Object {
        let response = try await cell.set(keypath: key, value: value, requester: owner)
        guard case .object(let object)? = response else { XCTFail("\(key): no object"); return [:] }
        return object
    }

    private func ok(_ key: String, _ value: ValueType, file: StaticString = #filePath, line: UInt = #line) async throws -> Object {
        let object = try await call(key, value)
        XCTAssertEqual(object["status"], .string("ok"), "\(key): \(object)", file: file, line: line)
        if case .object(let result)? = object["result"] { return result }
        return [:]
    }

    private func create(_ id: String, _ title: String, _ content: String = "", path: String? = nil, tags: [String] = []) async throws {
        var note: Object = ["id": .string(id), "title": .string(title), "content": .string(content),
                            "tags": .list(tags.map(ValueType.string)), "createdAtEpochMs": .integer(0), "updatedAtEpochMs": .integer(0)]
        if let path { note["path"] = .string(path) }
        _ = try await ok("vault.note.create", .object(note))
    }

    private func update(_ id: String, content: String) async throws {
        let note = try await ok("vault.note.get", .string(id))
        var changed = note
        changed["content"] = .string(content)
        _ = try await ok("vault.note.update", .object(changed))
    }

    private func state() async throws -> VaultStatePayload {
        let value = try await cell.get(keypath: "vault.state", requester: owner)
        return try VaultCellCodec.decode(value)
    }

    /// Sorted "from>to" (or "from>ref:x") for one relationship; canonical, never whole ValueType equality.
    private func edges(_ relationship: String = "wiki") async throws -> [String] {
        try await state().links.filter { $0.relationship == relationship }
            .map { $0.isExternal ? "\($0.fromNoteID)>ref:\($0.toRef!)" : "\($0.fromNoteID)>\($0.toNoteID)" }.sorted()
    }

    private func content(_ id: String) async throws -> String {
        let note = try await ok("vault.note.get", .string(id))
        guard case .string(let text)? = note["content"] else { return "" }
        return text
    }

    // MARK: test.hvelv.lenker-folger-teksten

    func testWikiLinksFollowTheText() async throws {
        try await create("a", "Aktør-nettverksteori")
        try await create("b", "Latour 2005")
        try await create("c", "Utkast", "Se [[Latour 2005]] og [[aktør-nettverksteori|ANT]] og [[Finnes ikke]].")
        let v1 = try await edges()
        XCTAssertEqual(v1, ["c>a", "c>b"])

        try await update("c", content: "Bare [[Latour 2005#Kapittel 1]] nå.")
        let v2 = try await edges()
        XCTAssertEqual(v2, ["c>b"], "a link removed from the text disappears")

        // A note created later resolves references written before it existed.
        try await create("d", "Finnes ikke", "")
        try await update("c", content: "[[Latour 2005]] [[Finnes ikke]]")
        let v3 = try await edges()
        XCTAssertEqual(v3, ["c>b", "c>d"])
    }

    func testHandMadeLinksSurviveTextChanges() async throws {
        try await create("a", "A")
        try await create("b", "B", "ingen lenker")
        _ = try await ok("vault.link.add", .object(["fromNoteID": .string("b"), "toNoteID": .string("a"),
                                                    "relationship": .string("related"), "createdAtEpochMs": .integer(0)]))
        try await update("b", content: "fortsatt ingen lenker")
        let v4 = try await edges("related")
        XCTAssertEqual(v4, ["b>a"])
    }

    func testWorkbenchReferencesBecomeExternalLinks() async throws {
        try await create("a", "Kapittel 2", "Se [[wb:HD-0741]].")
        let v5 = try await edges()
        XCTAssertEqual(v5, ["a>ref:wb:HD-0741"])
        _ = try await ok("vault.link.add", .object(["fromNoteID": .string("a"), "toNoteID": .string(""), "toRef": .string("wb:P-sara"),
                                                    "relationship": .string("workbench"), "createdAtEpochMs": .integer(0)]))
        let v6 = try await edges("workbench")
        XCTAssertEqual(v6, ["a>ref:wb:P-sara"])
        let backlinks = try await ok("vault.links.backlinks", .string("a"))
        XCTAssertEqual(backlinks["count"], .integer(0), "an external link is no backlink to a note")
        let both = try await call("vault.link.add", .object(["fromNoteID": .string("a"), "toNoteID": .string("a"), "toRef": .string("wb:x"),
                                                             "relationship": .string("workbench"), "createdAtEpochMs": .integer(0)]))
        XCTAssertEqual(both["status"], .string("error"))
    }

    // MARK: test.hvelv.notat-livssyklus

    func testRenameRewritesLinksKeepingHeadingAndAlias() async throws {
        try await create("t", "Unik representasjon")
        try await create("u", "Bruker", "[[Unik representasjon]], [[unik representasjon#Kilder|kildene]] og [[Annet]]")
        let result = try await ok("vault.note.rename", .object(["id": .string("t"), "title": .string("Unik representasjon av personer")]))
        XCTAssertEqual(result["title"], .string("Unik representasjon av personer"))
        XCTAssertEqual(result["rewrittenNoteIDs"], .list([.string("u")]))
        let v7 = try await content("u")
        XCTAssertEqual(v7,
                       "[[Unik representasjon av personer]], [[Unik representasjon av personer#Kilder|kildene]] og [[Annet]]")
        let v8 = try await edges()
        XCTAssertEqual(v8, ["u>t"])
    }

    func testMoveToFolderAndListByFolder() async throws {
        try await create("a", "A", path: "Lesenotater")
        try await create("b", "B", "[[Lesenotater/A]]", path: "/Utkast//")
        try await create("c", "C", path: "Lesenotater/2025")
        let v9 = try await state().notes.first { $0.id == "b" }?.path
        XCTAssertEqual(v9, "Utkast", "path is normalized")

        let moved = try await ok("vault.note.move", .object(["id": .string("a"), "path": .string("Begreper")]))
        XCTAssertEqual(moved["path"], .string("Begreper"))
        let v10 = try await content("b")
        XCTAssertEqual(v10, "[[Begreper/A]]", "a folder-qualified link follows the move")
        let v11 = try await edges()
        XCTAssertEqual(v11, ["b>a"])

        let shallow = try await ok("vault.note.list", .object(["path": .string("Lesenotater")]))
        XCTAssertEqual(shallow["total"], .integer(0))
        let deep = try await ok("vault.note.list", .object(["path": .string("Lesenotater"), "includeSubfolders": .bool(true)]))
        XCTAssertEqual(deep["total"], .integer(1))
        let top = try await ok("vault.note.list", .object(["path": .string("")]))
        XCTAssertEqual(top["total"], .integer(0))
    }

    func testDeleteToTrashAndRestore() async throws {
        try await create("a", "A")
        try await create("b", "B", "[[A]]")
        _ = try await ok("vault.link.add", .object(["fromNoteID": .string("a"), "toNoteID": .string("b"),
                                                    "relationship": .string("related"), "createdAtEpochMs": .integer(0)]))
        let trashed = try await ok("vault.note.delete", .string("a"))
        guard case .integer(let deletedAt)? = trashed["deletedAtEpochMs"], case .integer(let purgeAt)? = trashed["purgeAtEpochMs"] else {
            return XCTFail("missing trash times")
        }
        XCTAssertEqual(purgeAt - deletedAt, VaultCell.trashRetentionDays * 86_400_000)
        var snapshot = try await state()
        XCTAssertEqual(snapshot.notes.map(\.id), ["b"])
        XCTAssertEqual(snapshot.trash?.map(\.note.id), ["a"])
        XCTAssertTrue(snapshot.links.isEmpty, "links of a trashed note leave the graph")

        let recreate = try await call("vault.note.create", .object(["id": .string("a"), "title": .string("Ny"), "content": .string(""),
            "tags": .list([]), "createdAtEpochMs": .integer(0), "updatedAtEpochMs": .integer(0)]))
        XCTAssertEqual(recreate["status"], .string("error"), "an id in the trash cannot be reused")

        _ = try await ok("vault.note.restore", .string("a"))
        snapshot = try await state()
        XCTAssertEqual(snapshot.notes.map(\.id).sorted(), ["a", "b"])
        XCTAssertEqual(snapshot.trash?.count, 0)
        let v12 = try await edges()
        XCTAssertEqual(v12, ["b>a"])
        let v13 = try await edges("related")
        XCTAssertEqual(v13, ["a>b"])
    }

    func testTrashSurvivesEncodingRoundTrip() async throws {
        try await create("a", "A", path: "Mappe")
        _ = try await ok("vault.note.delete", .string("a"))
        let data = try JSONEncoder().encode(cell)
        let decoded = try JSONDecoder().decode(VaultCell.self, from: data)
        let roundTrip = try JSONEncoder().encode(decoded)
        let before = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let after = try JSONSerialization.jsonObject(with: roundTrip) as? [String: Any]
        XCTAssertEqual((before?["trashByID"] as? [String: Any])?.keys.sorted(), ["a"])
        XCTAssertEqual((after?["trashByID"] as? [String: Any])?.keys.sorted(), ["a"])
    }

    // MARK: test.hvelv.tilbakelenker

    func testUnlinkedMentionsAndLinkingOne() async throws {
        try await create("t", "Unik representasjon")
        try await create("m", "Metode", "Vi spør om unik representasjon av personer.")
        try await create("l", "Lenket", "[[Unik representasjon]] og unik representasjon igjen")
        try await create("w", "Ord", "Ikke unikrepresentasjon.")
        let mentions = try await ok("vault.mentions.unlinked", .string("t"))
        guard case .list(let rows)? = mentions["mentions"] else { return XCTFail("no mentions") }
        let ids = rows.compactMap { row -> String? in if case .object(let o) = row, case .string(let id)? = o["id"] { return id }; return nil }
        XCTAssertEqual(ids, ["m"], "a note that already links is not a mention; a word part is not a mention")

        _ = try await ok("vault.mentions.link", .object(["id": .string("t"), "fromID": .string("m")]))
        let v14 = try await content("m")
        XCTAssertEqual(v14, "Vi spør om [[Unik representasjon|unik representasjon]] av personer.")
        let v15 = try await edges()
        XCTAssertEqual(v15, ["l>t", "m>t"])
    }

    // MARK: test.hvelv.dagens-og-maler

    func testDailyNoteIsCreatedOncePerDay() async throws {
        let first = try await ok("vault.note.daily", .object(["date": .string("2026-12-18"), "titlePrefix": .string("Dagbok"), "path": .string("Dagbok")]))
        XCTAssertEqual(first["id"], .string("daily-2026-12-18"))
        XCTAssertEqual(first["title"], .string("Dagbok 2026-12-18"))
        XCTAssertEqual(first["path"], .string("Dagbok"))
        try await update("daily-2026-12-18", content: "skrevet")
        let again = try await ok("vault.note.daily", .object(["date": .string("2026-12-18"), "titlePrefix": .string("Dagbok")]))
        XCTAssertEqual(again["content"], .string("skrevet"))
        let v16 = try await state().notes.count
        XCTAssertEqual(v16, 1)
    }

    // MARK: test.hvelv.sok

    func testSearchCoversTitleContentAndFolder() async throws {
        try await create("a", "Latour", "aktør", path: "Lesenotater")
        try await create("b", "Floridi", "informasjon om aktør", path: "Lesenotater")
        try await create("c", "Intervju", "ingenting", path: "Intervjuer")
        let hit = try await ok("vault.note.list", .object(["text": .string("aktør"), "path": .string("Lesenotater")]))
        XCTAssertEqual(hit["total"], .integer(2))
        let title = try await ok("vault.note.list", .object(["text": .string("intervju")]))
        XCTAssertEqual(title["total"], .integer(1))
    }

    // MARK: test.hvelv.rundtur

    func testExportThenImportRoundTrips() async throws {
        try await create("a", "Latour 2005", "Om [[ANT]] #lesing", path: "Lesenotater", tags: ["kilde"])
        try await create("b", "ANT", "Begrep", path: "Begreper")
        try await create("c", "Samme navn", "1", path: "X")
        try await create("d", "Samme navn", "2", path: "X")
        let export = try await ok("vault.export", .object(["fileName": .string("hvelv")]))
        XCTAssertEqual(export["fileName"], .string("hvelv.zip"))
        guard case .string(let b64)? = export["base64"], let zip = Data(base64Encoded: b64),
              let files = VaultArchive.unzipStored(zip) else { return XCTFail("export is not a readable zip") }
        XCTAssertEqual(files.map(\.path).sorted(),
                       ["Begreper/ANT.md", "Lesenotater/Latour 2005.md", "X/Samme navn (2).md", "X/Samme navn.md"])
        let latour = try XCTUnwrap(files.first { $0.path == "Lesenotater/Latour 2005.md" })
        XCTAssertEqual(latour.content, "---\nid: a\ntags: [kilde]\n---\nOm [[ANT]] #lesing")

        // Into an empty vault: same notes, folders, tags and links.
        let other = await VaultCell(owner: owner)
        let payload: ValueType = .object(["files": .list(files.map { .object(["path": .string($0.path), "content": .string($0.content)]) })])
        guard case .object(let response)? = try await other.set(keypath: "vault.import", value: payload, requester: owner),
              case .object(let result)? = response["result"] else { return XCTFail("import failed") }
        XCTAssertEqual(result["created"], .integer(4))
        let copied: VaultStatePayload = try VaultCellCodec.decode(try await other.get(keypath: "vault.state", requester: owner))
        let original = try await state()
        func summary(_ s: VaultStatePayload) -> [String] {
            s.notes.map { "\($0.id)|\($0.path ?? "")|\($0.title)|\($0.tags.joined(separator: ","))|\($0.content)" }.sorted()
        }
        XCTAssertEqual(summary(copied), summary(original))
        XCTAssertEqual(copied.links.map { "\($0.fromNoteID)>\($0.toNoteID)" }.sorted(), original.links.map { "\($0.fromNoteID)>\($0.toNoteID)" }.sorted())
    }

    func testImportOfAnObsidianFolder() async throws {
        let files: [ValueType] = [
            .object(["path": .string("Master/Lesing/Habermas.md"), "content": .string("---\ntags:\n  - kilde\naliases: [H]\n---\nSe [[Metode]] og [[Mangler]]. #teori")]),
            .object(["path": .string("Master/Metode.md"), "content": .string("# Metode\nIngen tagger her, bare overskrift.")]),
            .object(["path": .string("Master/bilder/figur.png"), "content": .string("")])
        ]
        let result = try await ok("vault.import", .object(["files": .list(files)]))
        XCTAssertEqual(result["created"], .integer(2))
        guard case .list(let issues)? = result["issues"] else { return XCTFail("no issues list") }
        let codes = issues.compactMap { issue -> String? in if case .object(let o) = issue, case .string(let c)? = o["code"] { return c }; return nil }.sorted()
        XCTAssertEqual(codes, ["not_markdown", "unresolved_link"])
        let notes = try await state().notes
        let habermas = try XCTUnwrap(notes.first { $0.title == "Habermas" })
        XCTAssertEqual(habermas.path, "Master/Lesing")
        XCTAssertEqual(habermas.tags, ["kilde"])
        let byInlineTag = try await ok("vault.note.list", .object(["tags": .list([.string("teori")])]))
        XCTAssertEqual(byInlineTag["total"], .integer(1), "inline #tags count when filtering")
        XCTAssertTrue(habermas.content.hasPrefix("---\naliases: [H]\n---\n"), "unknown properties are kept")
        XCTAssertEqual(notes.first { $0.title == "Metode" }?.tags, [])
        let v17 = try await edges().count
        XCTAssertEqual(v17, 1)

        // Importing the same folder again updates, it does not duplicate.
        let again = try await ok("vault.import", .object(["files": .list(files)]))
        XCTAssertEqual(again["created"], .integer(0))
        XCTAssertEqual(again["updated"], .integer(2))
    }

    func testImportOfAZippedObsidianVault() async throws {
        let result = try await ok("vault.import", .object(["archiveBase64": .string(VaultNotebookFixtureTests.deflateZipBase64)]))
        XCTAssertEqual(result["created"], .integer(4), "Habermas, Metode, Lang and Lagret; the png is reported")
        let notes = try await state().notes
        XCTAssertEqual(notes.first { $0.title == "Habermas" }?.path, "Lesing", "the zip's top folder is dropped")
        let v18 = try await edges()
        XCTAssertEqual(v18.count, 1)
        let bad = try await call("vault.import", .object(["archiveBase64": .string("aGVp")]))
        XCTAssertEqual(bad["status"], .string("error"))
    }

    // MARK: pure text rules (fixtures for Python and Go)

    func testTextRules() {
        XCTAssertEqual(VaultNoteText.wikiReferences(in: "[[A]] [[B#h|x]] [[ ]] [[C\nD]] [[wb:HD-1]]").map(\.target), ["A", "B", "wb:HD-1"])
        XCTAssertEqual(VaultNoteText.normalizedPath(" /a//b/../c/ "), "a/b/c")
        XCTAssertEqual(VaultNoteText.inlineTags(in: "# Overskrift\ntekst #tag1 og #a/b, ikke e#post eller [[#x]] eller #123"), ["tag1", "a/b"])
        XCTAssertNil(VaultNoteText.mentionSnippet(of: "ANT", in: "PLANTE"))
        XCTAssertEqual(VaultArchive.safeFileName("A/B: C?"), "A-B- C-")
        XCTAssertEqual(VaultArchive.crc32(Data("123456789".utf8)), 0xCBF43926)
    }
}
