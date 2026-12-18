// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

#if os(macOS)
import AppKit
import XCTest
@testable import CellApple

/// PDD notathvelv WP7: the macOS rich Markdown editor shows headings and
/// [[links]], and saving gives back the same Markdown (no backslash growth).
final class RichMarkdownBridgeTests: XCTestCase {
    private func roundTrip(_ markdown: String) -> String {
        let font = RichMarkdownBridge.baseFont()
        let attributed = RichMarkdownBridge.attributedString(from: markdown, baseFont: font, textColor: .labelColor)
        return RichMarkdownBridge.markdown(from: attributed)
    }

    func testHeadingsLinksAndEscapesSurviveSaving() {
        let markdown = """
        # Kapittel 2
        ## Metode
        Se [[Intervjuer#Runde 1|første runde]] og [[wb:task/HD-1]].
        Stjerne \\* og \\` og \\\\ står som tegn.
        - punkt med **fet** og *kursiv*
        """
        XCTAssertEqual(roundTrip(markdown), markdown)
        XCTAssertEqual(roundTrip(roundTrip(markdown)), markdown)
    }

    func testLinkShowsLabelAndCarriesItsBody() {
        let font = RichMarkdownBridge.baseFont()
        let attributed = RichMarkdownBridge.attributedString(from: "Se [[Intervjuer#Runde 1|første runde]]", baseFont: font, textColor: .labelColor)
        XCTAssertEqual(attributed.string, "Se første runde")
        let body = attributed.attribute(RichMarkdownBridge.wikiLinkAttribute, at: 4, effectiveRange: nil) as? String
        XCTAssertEqual(body, "Intervjuer#Runde 1|første runde")
        XCTAssertNotNil(attributed.attribute(.link, at: 4, effectiveRange: nil))
    }

    func testHeadingIsLargerAndNotWrittenAsBold() {
        let font = RichMarkdownBridge.baseFont()
        let attributed = RichMarkdownBridge.attributedString(from: "# Tittel", baseFont: font, textColor: .labelColor)
        XCTAssertEqual(attributed.string, "Tittel")
        let headingFont = attributed.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        XCTAssertGreaterThan(headingFont?.pointSize ?? 0, font.pointSize)
        XCTAssertEqual(RichMarkdownBridge.markdown(from: attributed), "# Tittel")
    }
}
#endif
