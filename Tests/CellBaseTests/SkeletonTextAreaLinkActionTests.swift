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
