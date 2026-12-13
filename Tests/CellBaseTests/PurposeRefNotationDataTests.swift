// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@testable import CellBase

/// purposeRef: purpose://purpose-refs.read-and-required (F0, A6, A7)
///
/// The registry-free helpers on `PurposeRefNotation` that read refs from stored data,
/// and the types that use them. The form itself is covered by the shared `syntax` and
/// `normalize` fixtures in `PurposeRefNotationTests`.
final class PurposeRefNotationDataTests: XCTestCase {

    func testNormalizeLegacyRewritesOnlyTheCandidateForm() {
        XCTAssertEqual(PurposeRefNotation.normalizeLegacy("purpose://candidate.game-workshop"), "purpose://game-workshop")
        XCTAssertEqual(PurposeRefNotation.normalizeLegacy("  purpose://candidate.game-workshop.root "), "purpose://game-workshop.root")
        XCTAssertEqual(PurposeRefNotation.normalizeLegacy("candidate.game-workshop"), "purpose://game-workshop")
        XCTAssertNil(PurposeRefNotation.normalizeLegacy("purpose://game-workshop"), "already canonical: nothing to rewrite")
        XCTAssertNil(PurposeRefNotation.normalizeLegacy("purpose.game-workshop"))
        XCTAssertNil(PurposeRefNotation.normalizeLegacy("purpose:game workshop"))
        XCTAssertNil(PurposeRefNotation.normalizeLegacy("purpose://candidate.Game_Workshop"), "no guessing after the rewrite")
        XCTAssertNil(PurposeRefNotation.normalizeLegacy("purpose://candidate.draft.x"), "rewritten ref would still be reserved")
        XCTAssertNil(PurposeRefNotation.normalizeLegacy("purpose://candidate."))
    }

    func testNormalizeFormMatchesNormalizeWithAnEmptyRegistry() throws {
        let notation = PurposeRefNotation()
        for input in ["purpose://exchange.buy", " purpose://exchange.buy. ", "candidate.x.y", "purpose://Bad", "purpose.chat", "", "purpose://tmp"] {
            let form = PurposeRefNotation.normalizeForm(input)
            switch form {
            case .success(let ref): XCTAssertEqual(try notation.normalize(input), ref, input)
            case .failure(let error):
                XCTAssertThrowsError(try notation.normalize(input), input) { thrown in
                    XCTAssertEqual(thrown as? PurposeRefNotationError, error, input)
                }
            }
        }
    }

    func testPartitionKeepsValidRewritesLegacyAndSetsTheRestAside() {
        let (valid, invalid) = PurposeRefNotation.partition([
            "purpose://exchange.buy",
            " purpose://candidate.game-workshop ",
            "purpose:Domenespesifikk RAG",
            "purpose.research",
            "and",
            "",
            "purpose://exchange.buy",
            "purpose://game-workshop",
            "purpose://exchange.buy.",
            "purpose://help.ask);"
        ])
        XCTAssertEqual(valid, ["purpose://exchange.buy", "purpose://game-workshop", "purpose://help.ask"],
                       "trailing .,;:) is trimmed as normalize trims it")
        XCTAssertEqual(invalid, ["purpose:Domenespesifikk RAG", "purpose.research", "and"])
    }

    // MARK: A7 — refs read from old data

    func testDiscoveryDecodeSetsInvalidRefsAsideAndRewritesLegacy() throws {
        let json = """
        {"purpose":"Domenespesifikk RAG-utforskning","interests":["rag"],"menuSlots":[],
         "purposeRefs":["purpose://research.rag","purpose://candidate.rag-gateway.explore","purpose.research","purpose:Domenespesifikk RAG-utforskning","create"]}
        """
        let discovery = try JSONDecoder().decode(CellConfigurationDiscovery.self, from: Data(json.utf8))
        XCTAssertEqual(discovery.purposeRefs, ["purpose://rag-gateway.explore", "purpose://research.rag"])
        XCTAssertEqual(discovery.invalidPurposeRefs, ["create", "purpose.research", "purpose:Domenespesifikk RAG-utforskning"])
        XCTAssertEqual(discovery.purpose, "Domenespesifikk RAG-utforskning", "the free-text label is kept as a label")

        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(discovery)) as? [String: Any]
        XCTAssertEqual(encoded?["purposeRefs"] as? [String], ["purpose://rag-gateway.explore", "purpose://research.rag"])
        XCTAssertNil(encoded?["invalidPurposeRefs"], "the rejected refs are reported, never written back")
    }

    func testOldConfigurationWithOnlyInvalidRefsStillDecodes() throws {
        let json = """
        {"name":"Old","discovery":{"purpose":"Chat","interests":[],"menuSlots":[],"purposeRefs":["chat","purpose.chat"]}}
        """
        let configuration = try JSONDecoder().decode(CellConfiguration.self, from: Data(json.utf8))
        XCTAssertEqual(configuration.discovery?.purposeRefs, [])
        XCTAssertEqual(configuration.discovery?.invalidPurposeRefs, ["chat", "purpose.chat"])
    }

    func testCatalogEntryDecodeSetsInvalidRefsAside() throws {
        let entry = ConfigurationCatalogEntryContract(
            id: "entry-1",
            sourceCellEndpoint: "cell:///Catalog",
            sourceCellName: "Catalog",
            purpose: "Discover",
            purposeRefs: ["purpose://discovery.catalog"]
        )
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(entry)) as? [String: Any])
        object["purposeRefs"] = ["purpose://discovery.catalog", "purpose://candidate.catalog.browse", "and", "purpose.chat"]
        let data = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(ConfigurationCatalogEntryContract.self, from: data)
        XCTAssertEqual(decoded.purposeRefs, ["purpose://discovery.catalog", "purpose://catalog.browse"])
        XCTAssertEqual(decoded.invalidPurposeRefs, ["and", "purpose.chat"])
        XCTAssertEqual(decoded.id, "entry-1")
        XCTAssertEqual(decoded.purpose, "Discover")

        let reencoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as? [String: Any])
        XCTAssertNil(reencoded["invalidPurposeRefs"])
        XCTAssertEqual(Set(reencoded.keys), Set(object.keys), "same keys as before the custom decoder")
    }

    // MARK: A7 — descriptors written in code

    func testEntityAtlasDescriptorRefsHaveThePurposeForm() async throws {
        let vault = MockIdentityVault()
        CellBase.defaultIdentityVault = vault
        let maybeOwner = await vault.identity(for: "private", makeNewIfNotFound: true)
        let owner = try XCTUnwrap(maybeOwner)
        let cells: [any EntityAtlasDescribing] = [
            await CommonsTaxonomyCell(owner: owner),
            await EntityAtlasInspectorCell(owner: owner)
        ]
        for cell in cells {
            let descriptor = try await cell.entityAtlasDescriptor(requester: owner)
            let name = descriptor.title ?? String(describing: type(of: cell))
            XCTAssertFalse(descriptor.purposeRefs.isEmpty, name)
            for ref in descriptor.purposeRefs {
                XCTAssertNil(PurposeRefNotation.checkSyntax(ref), "\(name): \(ref)")
            }
        }
    }
}

final class PurposeRefAcceptedAsWrittenTests: XCTestCase {
    func testTheNotationsFormAndTheExactLegacyFormAreAcceptedAsWritten() {
        for ref in ["purpose://exchange.buy", "purpose://root", "purpose://prompt.unknown", "purpose://candidate.game-workshop.root"] {
            XCTAssertTrue(PurposeRefNotation.isAcceptedAsWritten(ref), ref)
        }
        XCTAssertEqual(PurposeRefNotation.canonicalForNewData("purpose://candidate.game-workshop.root"), "purpose://game-workshop.root")
        XCTAssertEqual(PurposeRefNotation.canonicalForNewData("purpose://exchange.buy"), "purpose://exchange.buy")
    }

    func testWhatPrefixChecksLetThroughIsRefused() {
        for ref in ["purpose://access.audit/x", "purpose://a_b", "purpose://Bad", "purpose://a..b", "purpose://unknown",
                    "purpose://candidate.", "purpose://candidate.Bad", " purpose://exchange.buy", "purpose://exchange.buy.", "purpose://"] {
            XCTAssertFalse(PurposeRefNotation.isAcceptedAsWritten(ref), ref)
            XCTAssertNil(PurposeRefNotation.canonicalForNewData(ref), ref)
        }
    }
}
