// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@testable import CellBase

/// Menu names per language (Kjetil 2026-12-21: «alt skal kunne oversettes»; Hvelv / Vault).
final class CellConfigurationDisplayNameTests: XCTestCase {
    private func configuration() -> CellConfiguration {
        var configuration = CellConfiguration(name: "Vault Studio")
        configuration.discovery = CellConfigurationDiscovery(localizedText: [
            "nb-NO": CellConfigurationDiscoveryLocalization(name: "Hvelv"),
            "en-US": CellConfigurationDiscoveryLocalization(name: "Vault")
        ])
        return configuration
    }

    func testDisplayNameFollowsLocaleThenLanguageThenName() {
        let configuration = configuration()
        XCTAssertEqual(configuration.displayName(locale: "nb-NO"), "Hvelv")
        XCTAssertEqual(configuration.displayName(locale: "en-US"), "Vault")
        XCTAssertEqual(configuration.displayName(locale: "en-GB"), "Vault")
        XCTAssertEqual(configuration.displayName(locale: "no"), "Hvelv")
        XCTAssertEqual(configuration.displayName(locale: "de-DE"), "Vault Studio")
    }

    func testNameRoundTripsAndOldJSONWithoutNameOrInterestsDecodes() throws {
        let data = try JSONEncoder().encode(configuration())
        let decoded = try JSONDecoder().decode(CellConfiguration.self, from: data)
        XCTAssertEqual(decoded.discovery?.localizedText["en-US"]?.name, "Vault")
        let old = try JSONDecoder().decode(CellConfigurationDiscoveryLocalization.self, from: Data(#"{"purpose":"Notater"}"#.utf8))
        XCTAssertNil(old.name)
        XCTAssertEqual(old.interests, [])
    }
}
