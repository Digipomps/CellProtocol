// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

//
//  VaultNotebookFixtureTests.swift
//  PDD notathvelv WP6 (test.hvelv.interop-fixtures).
//
//  Golden fixtures for the pure vault text rules (`VaultNoteText`) and the
//  Markdown archive (`VaultArchive`), so PyCellProtocol and GoCellProtocol
//  can prove they read and write notes, links and files exactly like Swift.
//
//  Regenerate:  HAVEN_WRITE_VAULT_FIXTURES=1 swift test --filter VaultNotebookFixtureTests
//  Verify:      swift test --filter VaultNotebookFixtureTests
//

import Foundation
import XCTest
@testable import CellBase

final class VaultNotebookFixtureTests: XCTestCase {

    static let fixtureURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/VaultNotebook/vault_notebook_text.v1.json")

    static let referenceTexts = [
        "Se [[Latour 2005]] og [[aktør-nettverksteori|ANT]] og [[Finnes ikke]].",
        "[[Metode#Utvalg|utvalget]] og [[ Metode # Analyse ]]",
        "[[wb:HD-0741]] [[WB: HD-0742|oppgaven]] [[wb:]]",
        "[[#bare overskrift]] [[ ]] [[a\nb]] [[ytre [[indre]]",
        "[[Mappe/Notat]] og [[mappe/notat#x]]",
        "uten lenker",
        "[[åpent",
    ]

    /// Written by Python `zipfile` with DEFLATE and data descriptors (as Finder and Obsidian do),
    /// with one stored entry, a top folder, `.obsidian/`, `__MACOSX/`, a folder entry and a binary file.
    static let deflateZipBase64 = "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"

    static let paths: [String?] = [nil, "", "/", "Kilder", "/Kilder//Bøker/", " Kilder / Bøker ", "a/./b/../c", "..", "Mappe/"]

    static let rewriteCases: [(text: String, oldKeys: [String], newTarget: String)] = [
        ("Se [[Latour 2005]] og [[latour 2005#Kap 2|kapittel 2]].", ["latour 2005"], "Latour (2005)"),
        ("[[Kilder/Latour]] og [[Latour]] og [[Annet]]", ["latour", "kilder/latour"], "Latour, Bruno"),
        ("Ingen treff [[Annet]]", ["latour"], "Ny"),
    ]

    static let mentionCases: [(title: String, text: String)] = [
        ("Latour 2005", "Jeg leste latour 2005 i går, og [[Latour 2005]] står også her."),
        ("ANT", "Vi bruker ANT som rammeverk."),
        ("ANT", "Ordet MANTRA inneholder ant, men ikke som ord."),
        ("Ab", "Ab er for kort."),
        ("Metode", "[[Metode]] er bare lenket."),
        ("Aktør", "En aktor uten aksent og en aktør med."),
        ("Intervju", String(repeating: "x", count: 60) + " Intervju " + String(repeating: "y", count: 60)),
        ("Intervju", "Linje en\nIntervju på linje to\nlinje tre"),
    ]

    static let tagTexts = [
        "# Overskrift\nTekst #idea og #metode/kvalitativ, ikke e#post eller #123 eller ##dobbel.",
        "[[#lenke]] #ok-tag #æøå #_under",
        "#først i teksten",
    ]

    static let fileNames = ["Latour 2005", "Hva er ANT?", "a/b\\c:d*e?f\"g<h>i|j#k^l[m]n", "   ", "  Navn  "]

    static let exportNotes: [VaultNoteRecord] = [
        VaultNoteRecord(id: "n1", title: "Latour 2005", content: "Om [[ANT]].", tags: ["kilde", "bok"], createdAtEpochMs: 0, updatedAtEpochMs: 0, path: "Kilder"),
        VaultNoteRecord(id: "n2", title: "ANT", content: "# ANT\nTeori.", tags: [], createdAtEpochMs: 0, updatedAtEpochMs: 0, path: nil),
        VaultNoteRecord(id: "n3", title: "ant", content: "Duplikat i samme mappe.", tags: ["idea"], createdAtEpochMs: 0, updatedAtEpochMs: 0, path: ""),
        VaultNoteRecord(id: "id: med kolon", title: "Hva er ANT?", content: "", tags: ["a b", "c,d"], createdAtEpochMs: 0, updatedAtEpochMs: 0, path: "Kilder/Spørsmål"),
    ]

    static let importFiles: [VaultArchive.File] = [
        .init(path: "Kilder/Latour 2005.md", content: "---\nid: n1\ntags: [kilde, bok]\n---\nOm [[ANT]]."),
        .init(path: "Notat uten front matter.md", content: "Bare tekst #idea"),
        .init(path: "Tagliste.md", content: "---\ntags:\n  - \"a\"\n  - '#b'\naliases: [x]\ncssclass: wide\n---\nKropp"),
        .init(path: "Tittel i front.md", content: "---\nid: \"q\\\"uote\"\ntitle: \"Hva er ANT?\"\ntags: a, b\n---\n"),
        .init(path: "bilde.png", content: "ikke markdown"),
        .init(path: "/Mappe//Under/Fil.MD", content: "---\r\nid: crlf\r\n---\r\nlinje\r\n"),
        .init(path: "Uavsluttet.md", content: "---\nid: x\nTekst uten slutt"),
        .init(path: "Slutt.md", content: "---\nid: slutt\n---"),
    ]

    static func reference(_ ref: VaultNoteText.WikiReference) -> ValueType {
        .object(["target": .string(ref.target),
                 "heading": ref.heading.map(ValueType.string) ?? .null,
                 "alias": ref.alias.map(ValueType.string) ?? .null])
    }

    static func optional(_ value: String?) -> ValueType { value.map(ValueType.string) ?? .null }

    static func build() -> ValueType {
        let refs: [ValueType] = referenceTexts.map { text in
            .object(["text": .string(text), "references": .list(VaultNoteText.wikiReferences(in: text).map(reference)),
                     "external": .list(VaultNoteText.wikiReferences(in: text).map { optional(VaultNoteText.externalTarget($0.target)) }),
                     "outsideLinks": .string(VaultNoteText.textOutsideLinks(text))])
        }
        let paths: [ValueType] = Self.paths.map { .object(["input": optional($0), "normalized": .string(VaultNoteText.normalizedPath($0))]) }
        let keys: [ValueType] = [("Latour 2005", ""), ("Latour 2005", "/Kilder/"), (" Æøå ", "A/B")].map { title, path in
            .object(["title": .string(title), "path": .string(path), "keys": .list(VaultNoteText.keys(title: title, path: path).map(ValueType.string))])
        }
        let rewrites: [ValueType] = rewriteCases.map { c in
            .object(["text": .string(c.text), "oldKeys": .list(c.oldKeys.map(ValueType.string)), "newTarget": .string(c.newTarget),
                     "output": .string(VaultNoteText.rewritingReferences(in: c.text, oldKeys: Set(c.oldKeys), newTarget: c.newTarget))])
        }
        let mentions: [ValueType] = mentionCases.map { c in
            .object(["title": .string(c.title), "text": .string(c.text),
                     "snippet": optional(VaultNoteText.mentionSnippet(of: c.title, in: c.text)),
                     "linked": optional(VaultNoteText.linkingFirstMention(of: c.title, in: c.text))])
        }
        let tags: [ValueType] = tagTexts.map { .object(["text": .string($0), "tags": .list(VaultNoteText.inlineTags(in: $0).map(ValueType.string))]) }
        let names: [ValueType] = fileNames.map { .object(["title": .string($0), "fileName": .string(VaultArchive.safeFileName($0))]) }
        let exported: [ValueType] = VaultArchive.exportFiles(notes: exportNotes).map { .object(["path": .string($0.path), "content": .string($0.content)]) }
        let notes: [ValueType] = exportNotes.map { n in
            .object(["id": .string(n.id), "title": .string(n.title), "content": .string(n.content),
                     "tags": .list(n.tags.map(ValueType.string)), "path": optional(n.path)])
        }
        let imported: [ValueType] = importFiles.map { file in
            var row: Object = ["path": .string(file.path), "content": .string(file.content)]
            if let note = VaultArchive.importedNote(from: file) {
                row["note"] = .object(["id": optional(note.id), "title": .string(note.title), "path": .string(note.path),
                                       "content": .string(note.content), "tags": .list(note.tags.map(ValueType.string))])
            } else {
                row["note"] = .null
            }
            return .object(row)
        }
        let zipFiles = [VaultArchive.File(path: "A.md", content: "---\nid: a\n---\nÆ"), VaultArchive.File(path: "Mappe/B.md", content: "b")]
        let zip = VaultArchive.zip(zipFiles)
        return .object([
            "schema": .string("haven.vault.notebook.fixtures.v1"),
            "workbenchPrefix": .string(VaultNoteText.workbenchPrefix),
            "trashRetentionDays": .integer(VaultCell.trashRetentionDays),
            "wikiReferences": .list(refs),
            "normalizedPath": .list(paths),
            "keys": .list(keys),
            "rewritingReferences": .list(rewrites),
            "mentions": .list(mentions),
            "inlineTags": .list(tags),
            "safeFileName": .list(names),
            "export": .object(["notes": .list(notes), "files": .list(exported)]),
            "import": .list(imported),
            "unzip": .object([
                "base64": .string(deflateZipBase64),
                "files": .list((VaultArchive.unzip(Data(base64Encoded: deflateZipBase64)!) ?? []).map {
                    .object(["path": .string($0.path), "content": .string($0.content)])
                })
            ]),
            "zip": .object(["files": .list(zipFiles.map { .object(["path": .string($0.path), "content": .string($0.content)]) }),
                            "base64": .string(zip.base64EncodedString()),
                            "crc32OfFirst": .integer(Int(VaultArchive.crc32(Data(zipFiles[0].content.utf8))))]),
        ])
    }

    static func canonical(_ value: ValueType) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        return try encoder.encode(value) + Data("\n".utf8)
    }

    func testFixturesMatchSwift() throws {
        let built = try Self.canonical(Self.build())
        if ProcessInfo.processInfo.environment["HAVEN_WRITE_VAULT_FIXTURES"] == "1" {
            try FileManager.default.createDirectory(at: Self.fixtureURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try built.write(to: Self.fixtureURL)
        }
        let stored = try Data(contentsOf: Self.fixtureURL)
        // Compare parsed JSON as sorted-key canonical bytes; never ValueType equality.
        let storedCanonical = try Self.canonical(JSONDecoder().decode(ValueType.self, from: stored))
        XCTAssertEqual(String(decoding: storedCanonical, as: UTF8.self), String(decoding: built, as: UTF8.self))
    }

    func testDeflateZipFromOtherToolsIsRead() throws {
        let files = try XCTUnwrap(VaultArchive.unzip(Data(base64Encoded: Self.deflateZipBase64)!))
        XCTAssertEqual(files.map(\.path), ["Lesing/Habermas.md", "Metode.md", "Lang.md", "bilder/figur.png", "Lagret.md"])
        XCTAssertEqual(files[1].content, "# Metode\nÆØÅ æøå")
        XCTAssertTrue(files[0].content.hasSuffix(String(repeating: "Gjentatt tekst. ", count: 40)))
        XCTAssertEqual(files[2].content.split(separator: " ").count, 900, "dynamic Huffman block decodes")
        XCTAssertEqual(files[3].content, "", "binary entries come back empty")
        XCTAssertEqual(files[4].content, "lagret uten komprimering")
        // Our own stored zip reads back through the same path.
        let own = [VaultArchive.File(path: "A.md", content: "a"), VaultArchive.File(path: "B/C.md", content: "c")]
        XCTAssertEqual(VaultArchive.unzip(VaultArchive.zip(own)), own)
    }

    func testZipFixtureReadsBack() throws {
        let files = [VaultArchive.File(path: "A.md", content: "---\nid: a\n---\nÆ"), VaultArchive.File(path: "Mappe/B.md", content: "b")]
        XCTAssertEqual(VaultArchive.unzipStored(VaultArchive.zip(files)), files)
    }
}
