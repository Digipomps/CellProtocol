// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@testable import CellBase

/// purposeRef: purpose://purpose-refs.read-and-required (F0, A6, A7)
///
/// The fixtures are a byte copy of `Book/haven_purpose_notation_v1.fixtures.json`
/// from CellProtocolDocuments, commit aa369219 on `claude/project-thread-qs586y`
/// (sha256 7c95b625…e99f). When the notation changes, copy the file again; the
/// counts below then tell you which cases moved.
final class PurposeRefFormatTests: XCTestCase {

    private struct Fixtures: Decodable {
        struct Normalize: Decodable {
            let input: String
            let ref: String?
            let error: String?
        }
        struct Node: Decodable {
            let purposeRef: String
            let formerRefs: [String]?
            let replacedBy: String?
        }
        let schema: String
        let normalize: [Normalize]
        let registry: [Node]
        let commons: [String: String]
    }

    private func loadFixtures() throws -> Fixtures {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/PurposeNotation/haven_purpose_notation_v1.fixtures.json")
        let fixtures = try JSONDecoder().decode(Fixtures.self, from: Data(contentsOf: url))
        XCTAssertEqual(fixtures.schema, "haven.purpose-notation.v1.fixtures")
        return fixtures
    }

    /// The form part of the shared fixtures. A case whose answer needs the
    /// registry (renames, retired refs, existence) or the commons mapping cannot
    /// be decided by the format alone; for those the test checks that the format
    /// does not contradict the expected answer, and counts them separately.
    func testNormalizeAgreesWithNotationFixturesOnTheFormatPart() throws {
        let fixtures = try loadFixtures()
        let registryCodes: Set<String> = ["unknown", "retired-without-successor"]
        var formatCases = 0
        var registryCases = 0

        for fixture in fixtures.normalize {
            let result = PurposeRefFormat.normalize(fixture.input)
            let got: String
            switch result {
            case .success(let ref): got = "ref:" + ref
            case .failure(let failure): got = "error:" + failure.rawValue
            }
            let expected = fixture.ref.map { "ref:" + $0 } ?? "error:" + (fixture.error ?? "?")
            if got == expected {
                formatCases += 1
                continue
            }
            registryCases += 1
            if let code = fixture.error {
                XCTAssertTrue(registryCodes.contains(code), "\(fixture.input): expected \(expected), got \(got)")
                XCTAssertTrue(got.hasPrefix("ref:"), "\(fixture.input): the form is valid, only the registry can reject it")
            } else if let ref = fixture.ref {
                XCTAssertTrue(PurposeRefFormat.isValid(ref), "\(fixture.input): expected ref \(ref) must be well formed")
                let viaCommons = fixtures.commons[fixture.input] != nil
                let viaRegistry = fixtures.registry.contains { node in
                    (node.formerRefs ?? []).contains(fixture.input) || node.purposeRef == fixture.input
                }
                XCTAssertTrue(viaCommons || viaRegistry, "\(fixture.input): \(expected) is not explained by commons or registry")
                if viaCommons {
                    XCTAssertEqual(got, "error:unmapped-commons-term", fixture.input)
                }
            }
        }
        // Measured against purpose_notation.py with an empty registry and no
        // commons map on 2026-12-04: 13 cases are decided by form, 5 need the registry.
        XCTAssertEqual(formatCases, 13)
        XCTAssertEqual(registryCases, 5)
    }

    func testEveryRegistryAndCommonsRefInFixturesIsWellFormed() throws {
        let fixtures = try loadFixtures()
        for node in fixtures.registry {
            XCTAssertNil(PurposeRefFormat.validate(node.purposeRef), node.purposeRef)
            if let replacedBy = node.replacedBy {
                XCTAssertNil(PurposeRefFormat.validate(replacedBy), replacedBy)
            }
        }
        for (term, ref) in fixtures.commons {
            XCTAssertEqual(PurposeRefFormat.validate(term), .notAPurposeRef, term)
            XCTAssertNil(PurposeRefFormat.validate(ref), ref)
        }
    }

    func testValidateReportsTheNotationFailureCodes() {
        XCTAssertNil(PurposeRefFormat.validate("purpose://exchange.buy"))
        XCTAssertNil(PurposeRefFormat.validate("purpose://root"))
        XCTAssertNil(PurposeRefFormat.validate("purpose://prompt.unknown"))
        XCTAssertNil(PurposeRefFormat.validate("purpose://a1-b2.c3"))
        XCTAssertEqual(PurposeRefFormat.validate(""), .notAPurposeRef)
        XCTAssertEqual(PurposeRefFormat.validate("purpose:create and manage"), .notAPurposeRef)
        XCTAssertEqual(PurposeRefFormat.validate("purpose.perspective-management"), .notAPurposeRef)
        XCTAssertEqual(PurposeRefFormat.validate(" purpose://exchange.buy"), .notAPurposeRef)
        XCTAssertEqual(PurposeRefFormat.validate("purpose://"), .badSyntax)
        XCTAssertEqual(PurposeRefFormat.validate("purpose://exchange.buy "), .badSyntax)
        XCTAssertEqual(PurposeRefFormat.validate("purpose://-exchange"), .badSyntax)
        XCTAssertEqual(PurposeRefFormat.validate("purpose://exchange-"), .badSyntax)
        XCTAssertEqual(PurposeRefFormat.validate("purpose://exchange..buy"), .badSyntax)
        XCTAssertEqual(PurposeRefFormat.validate("purpose://bytte.kjøp"), .badSyntax)
        XCTAssertEqual(PurposeRefFormat.validate("purpose://candidate.x"), .reservedFirstSegment)
        XCTAssertEqual(PurposeRefFormat.validate("purpose://tmp"), .reservedFirstSegment)
        XCTAssertEqual(PurposeRefFormat.validate("purpose://root.child"), nil, "root is not reserved as a first segment")
        XCTAssertEqual(PurposeRefFormat.validate("purpose://prompt.unknown.more"), nil)
        XCTAssertEqual(PurposeRefFormat.validate("purpose://unknown.more"), .reservedFirstSegment)
        XCTAssertNil(PurposeRefFormat.validate("purpose://" + String(repeating: "a", count: 118)))
        XCTAssertEqual(PurposeRefFormat.validate("purpose://" + String(repeating: "a", count: 119)), .tooLong)
    }

    func testNormalizeLegacyRewritesOnlyTheCandidateForm() {
        XCTAssertEqual(PurposeRefFormat.normalizeLegacy("purpose://candidate.game-workshop"), "purpose://game-workshop")
        XCTAssertEqual(PurposeRefFormat.normalizeLegacy("  purpose://candidate.game-workshop.root "), "purpose://game-workshop.root")
        XCTAssertEqual(PurposeRefFormat.normalizeLegacy("candidate.game-workshop"), "purpose://game-workshop")
        XCTAssertNil(PurposeRefFormat.normalizeLegacy("purpose://game-workshop"), "already canonical: nothing to rewrite")
        XCTAssertNil(PurposeRefFormat.normalizeLegacy("purpose.game-workshop"))
        XCTAssertNil(PurposeRefFormat.normalizeLegacy("purpose:game workshop"))
        XCTAssertNil(PurposeRefFormat.normalizeLegacy("purpose://candidate.Game_Workshop"), "no guessing after the rewrite")
        XCTAssertNil(PurposeRefFormat.normalizeLegacy("purpose://candidate.draft.x"), "rewritten ref would still be reserved")
        XCTAssertNil(PurposeRefFormat.normalizeLegacy("purpose://candidate."))
    }

    func testPartitionKeepsValidRewritesLegacyAndSetsTheRestAside() {
        let (valid, invalid) = PurposeRefFormat.partition([
            "purpose://exchange.buy",
            " purpose://candidate.game-workshop ",
            "purpose:Domenespesifikk RAG",
            "purpose.research",
            "and",
            "",
            "purpose://exchange.buy",
            "purpose://game-workshop"
        ])
        XCTAssertEqual(valid, ["purpose://exchange.buy", "purpose://game-workshop"])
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
                XCTAssertNil(PurposeRefFormat.validate(ref), "\(name): \(ref)")
            }
        }
    }
}
