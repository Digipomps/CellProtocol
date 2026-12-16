// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@testable import CellBase

/// The helper's knowledge must follow the code: an element the decoder knows
/// and the pack does not, or the other way round, fails here
/// (purpose://candidate.modellhjelp-skeleton.pack-follows-code).
final class SkeletonHelpPackTests: XCTestCase {

    func testPackListsExactlyTheElementsTheDecoderKnows() {
        let code = SkeletonConfigurationCheck.knownElementNames.subtracting(["Unsupported"])
        XCTAssertEqual(Set(SkeletonHelpPack.elementNames), code,
                       "Rebuild the pack: python3 commons/help-packs/skeleton/build_pack.py --cpd <CellProtocolDocuments>")
        for name in code {
            XCTAssertTrue(SkeletonHelpPack.text.contains("`\(name)`"), "\(name) missing from the pack text")
        }
    }

    func testPackNamesItsSources() {
        let ids = SkeletonHelpPack.sources.map(\.id)
        XCTAssertEqual(ids, ["haven-grunnmur", "skill", "schema-and-limits", "examples", "skeleton-spec",
                             "book-12", "book-22", "student-guide", "kallimachos"])
        for source in SkeletonHelpPack.sources {
            XCTAssertEqual(source.sha256.count, 64, source.id)
            XCTAssertTrue(SkeletonHelpPack.text.contains("<!-- part:\(source.id) sha256:\(source.sha256) -->"), source.id)
        }
    }

    func testSystemPromptCarriesRulesAndPack() {
        let prompt = SkeletonHelp.systemPrompt()
        XCTAssertTrue(prompt.contains(SkeletonHelpPack.text))
        XCTAssertTrue(prompt.contains("\"kind\": \"proposal\""))
        XCTAssertTrue(prompt.contains("Finn aldri på"))
    }

    // MARK: - Files in the repository (skipped when the tests run outside it)

    private func repoRoot() throws -> URL {
        var url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<4 {
            url.deleteLastPathComponent()
            if FileManager.default.fileExists(atPath: url.appendingPathComponent("commons/help-packs/skeleton/manifest.json").path) {
                return url
            }
        }
        throw XCTSkip("CellProtocol repository not available next to this test file")
    }

    func testGeneratedSwiftMatchesThePackFile() throws {
        let file = try repoRoot().appendingPathComponent("commons/help-packs/skeleton/skeleton-help-pack.v1.md")
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertEqual(text, SkeletonHelpPack.text + "\n", "Rebuild with build_pack.py")
    }

    func testSkillReferenceListsEveryElement() throws {
        let file = try repoRoot().appendingPathComponent("commons/skills/cellconfiguration-skeleton-authoring/references/schema-and-limits.md")
        let text = try String(contentsOf: file, encoding: .utf8)
        for name in SkeletonHelpPack.elementNames {
            XCTAssertTrue(text.contains("`\(name)`"), "schema-and-limits.md does not list \(name)")
        }
    }
}
