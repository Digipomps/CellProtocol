// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@testable import CellBase

/// PDD notathvelv WP7: `linkActionKeypath` overlever Swift-dekoding og -koding, så web-rendereren
/// får feltet når en innebygd konfigurasjon serveres fra Swift.
final class SkeletonTextAreaLinkActionTests: XCTestCase {
    func testLinkActionKeypathRoundTripsAndCountsAsAction() throws {
        let json = #"{"TextArea":{"sourceKeypath":"s.content","targetKeypath":"s.setContent","editorMode":"richMarkdown","linkActionKeypath":"s.openLink"}}"#
        let element = try JSONDecoder().decode(SkeletonElement.self, from: Data(json.utf8))
        guard case .TextArea(let area) = element else { return XCTFail("expected TextArea") }
        XCTAssertEqual(area.linkActionKeypath, "s.openLink")
        let encoded = String(data: try JSONEncoder().encode(element), encoding: .utf8) ?? ""
        XCTAssertTrue(encoded.contains(#""linkActionKeypath":"s.openLink""#), encoded)

        let plain = try JSONDecoder().decode(SkeletonElement.self, from: Data(#"{"TextArea":{"targetKeypath":"x"}}"#.utf8))
        let plainEncoded = String(data: try JSONEncoder().encode(plain), encoding: .utf8) ?? ""
        XCTAssertFalse(plainEncoded.contains("linkActionKeypath"))
    }
}

/// PDD notathvelv WP8: `downloadsResult` overlever Swift-dekoding og -koding.
final class SkeletonButtonDownloadTests: XCTestCase {
    func testDownloadsResultRoundTrips() throws {
        let json = #"{"Button":{"keypath":"s.export","label":"Eksporter","downloadsResult":true}}"#
        let element = try JSONDecoder().decode(SkeletonElement.self, from: Data(json.utf8))
        guard case .Button(let button) = element else { return XCTFail("expected Button") }
        XCTAssertEqual(button.downloadsResult, true)
        let encoded = String(data: try JSONEncoder().encode(element), encoding: .utf8) ?? ""
        XCTAssertTrue(encoded.contains(#""downloadsResult":true"#), encoded)
    }
}

final class SkeletonDownloadTests: XCTestCase {
    func testReadsNestedOrFlatFileAndRefusesAnswersWithoutOne() {
        let zip = "UEsFBgAAAAAAAAAAAAAAAAAAAAAAAA=="
        let nested = SkeletonDownload.from(.object(["status": .string("ok"), "download": .object([
            "fileName": .string("hvelv.zip"), "mimeType": .string("application/zip"), "base64": .string(zip)])]))
        XCTAssertEqual(nested?.fileName, "hvelv.zip")
        XCTAssertEqual(nested?.mimeType, "application/zip")
        XCTAssertEqual(nested?.data, Data(base64Encoded: zip))
        let flat = SkeletonDownload.from(.object(["filename": .string("../../etc/a.md"), "base64": .string("aGVp")]))
        XCTAssertEqual(flat?.fileName, "a.md")
        XCTAssertEqual(flat?.mimeType, "application/octet-stream")
        XCTAssertNil(SkeletonDownload.from(.object(["status": .string("ok")])))
        XCTAssertNil(SkeletonDownload.from(.object(["base64": .string("ikke base64!")])))
        XCTAssertNil(SkeletonDownload.from(.string("ok")))
    }
}

final class SkeletonWikiLinkTests: XCTestCase {
    func testPartsAndLabelMatchTheWebRenderer() {
        let full = SkeletonWikiLink(body: "Kapittel 2 # Metode | se metode")
        XCTAssertEqual(full.target, "Kapittel 2")
        XCTAssertEqual(full.heading, "Metode")
        XCTAssertEqual(full.alias, "se metode")
        XCTAssertEqual(full.label, "se metode")

        let heading = SkeletonWikiLink(body: "Kapittel 2#Metode")
        XCTAssertEqual(heading.label, "Kapittel 2 › Metode")

        let plain = SkeletonWikiLink(body: "wb:task/HD-1")
        XCTAssertEqual(plain.target, "wb:task/HD-1")
        XCTAssertEqual(plain.heading, "")
        XCTAssertEqual(plain.alias, "")
        XCTAssertEqual(plain.label, "wb:task/HD-1")
    }
}
