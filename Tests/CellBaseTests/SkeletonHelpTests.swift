// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@testable import CellBase

/// The helper's rules, run against the contract vectors in
/// `commons/help-packs/skeleton/contract/skeleton-help.v1.json` (copied
/// inline below so the suite runs without the repository) and a few cases
/// the vectors cannot express.
final class SkeletonHelpTests: XCTestCase {

    private let contracts = [SkeletonHelp.CellContract(endpoint: "cell:///ResearchNotes", keys: [
        .init(keypath: "interviews", operation: .get),
        .init(keypath: "summary", operation: .get),
        .init(keypath: "interview.add", operation: .set)
    ])]

    private func configuration(row: String = "VStack", button: String = "research.interview.add", extraReference: Bool = false) -> String {
        let extra = extraReference ? #", {"endpoint": "cell:///Unknown", "label": "other", "subscribeFeed": false}"# : ""
        return """
        {"name": "Intervjuer",
         "cellReferences": [{"endpoint": "cell:///ResearchNotes", "label": "research", "subscribeFeed": false}\(extra)],
         "skeleton": {"VStack": {"elements": [
           {"Text": {"text": "Intervjuer"}},
           {"List": {"keypath": "research.interviews",
                     "flowElementSkeleton": {"\(row)": {"elements": [{"Text": {"keypath": "place"}}, {"Text": {"keypath": "status"}}]}}}},
           {"Button": {"label": "Nytt intervju", "keypath": "\(button)"}},
           {"Text": {"keypath": "research.summary"}}
         ]}}}
        """
    }

    // MARK: verify

    func testCleanProposalPasses() {
        let verdict = SkeletonHelp.verify(configurationJSON: configuration(), contracts: contracts)
        XCTAssertTrue(verdict.passed, "\(verdict.report.findings) \(verdict.unknownKeypaths)")
        XCTAssertEqual(verdict.uncheckedEndpoints, [])
    }

    func testRowTemplateThatIsNotAVStackIsAFinding() {
        let verdict = SkeletonHelp.verify(configurationJSON: configuration(row: "HStack"), contracts: contracts)
        XCTAssertFalse(verdict.passed)
        XCTAssertEqual(verdict.report.findings.map(\.kind), [.flowElementNotVStack])
        XCTAssertEqual(verdict.unknownKeypaths, [])
    }

    func testKeyTheCellDoesNotHaveIsCaught() {
        let verdict = SkeletonHelp.verify(configurationJSON: configuration(button: "research.interview.save"), contracts: contracts)
        XCTAssertFalse(verdict.passed)
        XCTAssertEqual(verdict.unknownKeypaths, ["research.interview.save"])
        XCTAssertTrue(verdict.report.passed)
    }

    func testReferenceWithoutContractIsNotJudgedButNamed() {
        let verdict = SkeletonHelp.verify(configurationJSON: configuration(extraReference: true), contracts: contracts)
        XCTAssertTrue(verdict.passed)
        XCTAssertEqual(verdict.uncheckedEndpoints, ["cell:///Unknown"])
    }

    func testKeyUnderAKnownKeyIsAccepted() {
        let json = configuration().replacingOccurrences(of: "\"research.summary\"", with: "\"research.interviews.0.place\"")
        XCTAssertTrue(SkeletonHelp.verify(configurationJSON: json, contracts: contracts).passed)
    }

    // MARK: parse

    func testParseReadsEveryKind() {
        XCTAssertEqual(try SkeletonHelp.parse(#"{"kind":"explanation","text":"Radmalen er en HStack.","sources":["skeleton-check"]}"#).get(),
                       .explanation(text: "Radmalen er en HStack.", sources: ["skeleton-check"]))
        XCTAssertEqual(try SkeletonHelp.parse(#"{"kind":"cannot","text":"Det finnes ikke noe videoelement.","alternative":"Audio"}"#).get(),
                       .cannot(text: "Det finnes ikke noe videoelement.", alternative: "Audio"))
        let fenced = "Her er forslaget:\n```json\n{\"kind\":\"proposal\",\"summary\":\"VStack\",\"configuration\":{\"name\":\"x\",\"skeleton\":{\"Text\":{\"text\":\"a {b}\"}}}}\n```"
        guard case .proposal(let summary, let json)? = try? SkeletonHelp.parse(fenced).get() else {
            return XCTFail("fenced proposal not read")
        }
        XCTAssertEqual(summary, "VStack")
        XCTAssertTrue(json.contains("\"a {b}\""))
    }

    func testParseErrors() {
        XCTAssertEqual(SkeletonHelp.parse("Beklager, jeg vet ikke."), .failure(.noJSONObject))
        XCTAssertEqual(SkeletonHelp.parse(#"{"kind":"patch"}"#), .failure(.unknownKind("patch")))
        XCTAssertEqual(SkeletonHelp.parse(#"{"kind":"proposal","summary":"x"}"#), .failure(.missingField("configuration")))
    }

    // MARK: self-correction

    func testCleanShowsNewFindingsRetrySameFindingsStop() {
        let clean = SkeletonHelp.verify(configurationJSON: configuration(), contracts: contracts)
        let hstack = SkeletonHelp.verify(configurationJSON: configuration(row: "HStack"), contracts: contracts)
        let badKey = SkeletonHelp.verify(configurationJSON: configuration(button: "research.interview.save"), contracts: contracts)

        XCTAssertEqual(SkeletonHelp.next(after: clean, earlier: []), .show)
        guard case .retry(let message) = SkeletonHelp.next(after: hstack, earlier: []) else { return XCTFail("expected retry") }
        XCTAssertTrue(message.contains("VStack"))
        XCTAssertEqual(SkeletonHelp.next(after: hstack, earlier: [hstack.signature]), .stopRepeated)
        guard case .retry(let keyMessage) = SkeletonHelp.next(after: badKey, earlier: [hstack.signature]) else { return XCTFail("expected retry") }
        XCTAssertTrue(keyMessage.contains("research.interview.save"))
    }

    func testUnreadableReplyRetriesOnceThenStops() {
        guard case .retry = SkeletonHelp.next(after: .noJSONObject, earlier: []) else { return XCTFail("expected retry") }
        XCTAssertEqual(SkeletonHelp.next(after: .noJSONObject, earlier: [.noJSONObject]), .stopRepeated)
    }

    // MARK: context

    func testUserMessageCarriesQuestionDraftSelectionContractsAndFindings() throws {
        let finding = SkeletonConfigurationCheckFinding(kind: .flowElementNotVStack, path: "skeleton.VStack.elements[1]", message: "Radmalen er HStack")
        let message = SkeletonHelp.userMessage(.init(question: "Hvorfor vises ikke listen?", draftJSON: configuration(row: "HStack"),
                                                     selectionPath: "root.1", contracts: contracts, findings: [finding]))
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(message.utf8)) as? [String: Any])
        XCTAssertEqual(object["question"] as? String, "Hvorfor vises ikke listen?")
        XCTAssertEqual(object["selectionPath"] as? String, "root.1")
        XCTAssertEqual((object["draft"] as? [String: Any])?["name"] as? String, "Intervjuer")
        XCTAssertEqual(((object["contracts"] as? [[String: Any]])?.first?["keys"] as? [Any])?.count, 3)
        XCTAssertEqual(((object["findings"] as? [[String: Any]])?.first?["kind"] as? String), "flowElementNotVStack")
    }

    // MARK: vectors file

    func testContractVectorsAgreeWithSwift() throws {
        var url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        var file: URL?
        for _ in 0..<4 {
            url.deleteLastPathComponent()
            let candidate = url.appendingPathComponent("commons/help-packs/skeleton/contract/skeleton-help.v1.json")
            if FileManager.default.fileExists(atPath: candidate.path) { file = candidate; break }
        }
        guard let file else { throw XCTSkip("contract vectors not available next to this test file") }
        let doc = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let contractData = try JSONSerialization.data(withJSONObject: doc["contracts"] as Any)
        let vectorContracts = try JSONDecoder().decode([SkeletonHelp.CellContract].self, from: contractData)

        var verdicts: [String: SkeletonHelp.Verdict] = [:]
        for case let vector as [String: Any] in doc["verify"] as? [Any] ?? [] {
            let name = vector["name"] as? String ?? "?"
            let json = String(decoding: try JSONSerialization.data(withJSONObject: vector["configuration"] as Any), as: UTF8.self)
            let verdict = SkeletonHelp.verify(configurationJSON: json, contracts: vectorContracts)
            verdicts[name] = verdict
            let expect = vector["expect"] as? [String: Any] ?? [:]
            XCTAssertEqual(verdict.passed, expect["passed"] as? Bool, name)
            XCTAssertEqual(verdict.unknownKeypaths, expect["unknownKeypaths"] as? [String], name)
            XCTAssertEqual(verdict.uncheckedEndpoints, expect["uncheckedEndpoints"] as? [String], name)
            XCTAssertEqual(verdict.report.findings.map(\.kind.rawValue), expect["findingKinds"] as? [String], name)
        }
        for case let vector as [String: Any] in doc["parse"] as? [Any] ?? [] {
            let name = vector["name"] as? String ?? "?"
            let expect = vector["expect"] as? [String: Any] ?? [:]
            switch SkeletonHelp.parse(vector["reply"] as? String ?? "") {
            case .success(let answer):
                let kind: String
                switch answer { case .explanation: kind = "explanation"; case .proposal: kind = "proposal"; case .cannot: kind = "cannot" }
                XCTAssertEqual(kind, expect["kind"] as? String, name)
            case .failure(let error):
                let label: String
                switch error { case .noJSONObject: label = "noJSONObject"; case .unknownKind: label = "unknownKind"; case .missingField: label = "missingField" }
                XCTAssertEqual(label, expect["error"] as? String, name)
            }
        }
        for case let vector as [String: Any] in doc["steps"] as? [Any] ?? [] {
            let name = vector["name"] as? String ?? "?"
            let verdict = try XCTUnwrap(verdicts[vector["verifyCase"] as? String ?? ""], name)
            let earlier = (vector["earlier"] as? [String] ?? []).compactMap { verdicts[$0]?.signature }
            let step = SkeletonHelp.next(after: verdict, earlier: earlier)
            let label: String
            switch step { case .show: label = "show"; case .retry: label = "retry"; case .stopRepeated: label = "stopRepeated" }
            XCTAssertEqual(label, vector["expect"] as? String, name)
        }
    }
}
