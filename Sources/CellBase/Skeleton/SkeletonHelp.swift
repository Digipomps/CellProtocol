// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

//
//  SkeletonHelp.swift
//  CellBase
//
//  The rules of the language-model helper in the skeleton editor, without
//  state and without network (PDD modellhjelp-skeletonredigering 2026-12-13):
//
//  - what the model is told (`systemPrompt`, `userMessage`): the help pack,
//    the draft, the selection, the contracts of the cells the page uses and
//    the check findings;
//  - how its reply is read (`parse`): an explanation, a proposal (a whole
//    CellConfiguration) or «cannot be done today»;
//  - how a proposal is checked before anyone sees it (`verify`):
//    `SkeletonConfigurationCheck` plus keypaths the cell contracts do not have;
//  - when the helper corrects itself and when it stops (`next`): it retries
//    with the findings until the check is clean or the same findings come
//    back. There is no fixed number of rounds (Kjetil, G1 2026-12-13).
//
//  A proposal never changes anything by itself. The host shows it, and the
//  person accepts or rejects it; access is checked where the page is stored.
//  Python and Go hosts follow the same rules through the vectors in
//  `commons/help-packs/skeleton/contract/skeleton-help.v1.json`.
//
//  purpose://candidate.modellhjelp-skeleton.live-context
//  purpose://candidate.modellhjelp-skeleton.self-check
//  purpose://candidate.modellhjelp-skeleton.honest-limits
//

import Foundation

public enum SkeletonHelp {

    // MARK: - Context

    /// One key of a cell as its explore contract shows it.
    public struct ContractKey: Codable, Equatable, Sendable {
        public enum Operation: String, Codable, Sendable { case get, set }
        public var keypath: String
        public var operation: Operation
        public var summary: String?

        public init(keypath: String, operation: Operation, summary: String? = nil) {
            self.keypath = keypath
            self.operation = operation
            self.summary = summary
        }
    }

    /// The explored contract of one cell the page references.
    public struct CellContract: Codable, Equatable, Sendable {
        public var endpoint: String
        public var keys: [ContractKey]

        public init(endpoint: String, keys: [ContractKey]) {
            self.endpoint = endpoint
            self.keys = keys
        }
    }

    /// Everything sent with one question. The draft is sent whole: proposals
    /// are whole configurations, and the model needs the labels and the
    /// structure around the selection to keep the rest unchanged.
    public struct Context: Codable, Equatable, Sendable {
        public var question: String
        public var draftJSON: String
        public var selectionPath: String?
        public var contracts: [CellContract]
        public var findings: [SkeletonConfigurationCheckFinding]

        public init(question: String, draftJSON: String, selectionPath: String? = nil,
                    contracts: [CellContract] = [], findings: [SkeletonConfigurationCheckFinding] = []) {
            self.question = question
            self.draftJSON = draftJSON
            self.selectionPath = selectionPath
            self.contracts = contracts
            self.findings = findings
        }
    }

    // MARK: - What the model is told

    /// The instructions and the knowledge. The same for every question, so a
    /// provider can cache it.
    public static func systemPrompt() -> String {
        """
        Du er hjelperen i skeleton-redigereren i HAVEN. Personen redigerer en flate (en CellConfiguration) og spør deg om råd.

        Regler:
        - Svar på det språket personen skriver på, med vanlige ord. Vis JSON bare når det hjelper.
        - Bruk bare elementene i lista «Elementer som finnes i skeleton-formatet» og bare nøkler som står i kontraktene i konteksten. Finn aldri på et element, et felt eller en nøkkel.
        - Går ønsket ikke med dagens format eller renderere, svar med kind "cannot": si hva som ikke går, og hva som er det nærmeste som går i dag. Foreslå aldri ny renderer-oppførsel som om den finnes.
        - Et forslag er hele CellConfiguration-en i "configuration", med minst mulig endring. Behold alt annet som det er.
        - Du endrer aldri noe selv. Personen ser forslaget og godtar eller avviser det.
        - Tilgang avgjøres av cellens Agreement. Foreslå aldri å omgå tilgang; formål gir aldri rett.
        - Får du sjekkfunn tilbake etter et forslag, rett dem i et nytt forslag.

        Svar med nøyaktig ett JSON-objekt, uten tekst rundt:
        {"kind": "explanation", "text": "...", "sources": ["..."]}
        {"kind": "proposal", "summary": "...", "configuration": { ... }}
        {"kind": "cannot", "text": "...", "alternative": "..."}

        # Kunnskap

        \(SkeletonHelpPack.text)
        """
    }

    /// The question and the live context, as one JSON document.
    public static func userMessage(_ context: Context) -> String {
        var object: [String: Any] = [
            "question": context.question,
            "draft": (try? JSONSerialization.jsonObject(with: Data(context.draftJSON.utf8), options: [.fragmentsAllowed])) ?? context.draftJSON,
            "contracts": context.contracts.map { contract -> [String: Any] in
                ["endpoint": contract.endpoint,
                 "keys": contract.keys.map { key -> [String: Any] in
                     var row: [String: Any] = ["keypath": key.keypath, "operation": key.operation.rawValue]
                     if let summary = key.summary { row["summary"] = summary }
                     return row
                 }]
            },
            "findings": context.findings.map { ["kind": $0.kind.rawValue, "path": $0.path, "message": $0.message] }
        ]
        if let selection = context.selectionPath { object["selectionPath"] = selection }
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Reading the reply

    public enum Answer: Equatable, Sendable {
        case explanation(text: String, sources: [String])
        /// `configurationJSON` is the whole proposed configuration, sorted keys.
        case proposal(summary: String, configurationJSON: String)
        case cannot(text: String, alternative: String?)
    }

    public enum ParseError: Error, Equatable, Sendable {
        case noJSONObject
        case unknownKind(String)
        case missingField(String)
    }

    /// Reads the model's reply. Takes the first JSON object in it, also from a
    /// fenced block, so a model that wraps its answer is still understood.
    public static func parse(_ reply: String) -> Result<Answer, ParseError> {
        guard let object = firstJSONObject(in: reply) else { return .failure(.noJSONObject) }
        let kind = object["kind"] as? String ?? ""
        switch kind {
        case "explanation":
            guard let text = nonEmpty(object["text"]) else { return .failure(.missingField("text")) }
            return .success(.explanation(text: text, sources: (object["sources"] as? [Any])?.compactMap { $0 as? String } ?? []))
        case "proposal":
            guard let configuration = object["configuration"] as? [String: Any],
                  let data = try? JSONSerialization.data(withJSONObject: configuration, options: [.sortedKeys]) else {
                return .failure(.missingField("configuration"))
            }
            return .success(.proposal(summary: nonEmpty(object["summary"]) ?? "", configurationJSON: String(decoding: data, as: UTF8.self)))
        case "cannot":
            guard let text = nonEmpty(object["text"]) else { return .failure(.missingField("text")) }
            return .success(.cannot(text: text, alternative: nonEmpty(object["alternative"])))
        default:
            return .failure(.unknownKind(kind))
        }
    }

    // MARK: - Checking a proposal

    public struct Verdict: Equatable, Sendable {
        public var report: SkeletonConfigurationCheckReport
        /// Keypaths of a referenced cell with a known contract that the contract
        /// does not have, as written in the file.
        public var unknownKeypaths: [String]
        /// Referenced endpoints with no contract in the context: not checked.
        public var uncheckedEndpoints: [String]

        public var passed: Bool { report.passed && unknownKeypaths.isEmpty }

        /// What decides whether a new attempt is any better.
        public var signature: [String] {
            report.findings.map { "\($0.kind.rawValue)|\($0.path)|\($0.message)" }.sorted()
                + unknownKeypaths.map { "keypath|\($0)" }.sorted()
        }
    }

    /// Fields whose string value is a keypath.
    static let keypathFields: Set<String> = [
        "keypath", "actionKeypath", "valueKeypath", "sourceKeypath", "stateKeypath",
        "targetKeypath", "minKeypath", "maxKeypath", "selectionKeypath", "itemsKeypath"
    ]

    /// Checks a proposed configuration: the same check as `skeleton-check`,
    /// and every `<label>.<key>` against the contract of the cell behind the
    /// label. Keypaths inside rows are relative to the row and are not judged.
    public static func verify(configurationJSON: String, contracts: [CellContract],
                              requiredActionKeypaths: Set<String> = []) -> Verdict {
        let data = Data(configurationJSON.utf8)
        let report = SkeletonConfigurationCheck.check(json: data, requiredActionKeypaths: requiredActionKeypaths)
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return Verdict(report: report, unknownKeypaths: [], uncheckedEndpoints: [])
        }
        var labelToEndpoint: [String: String] = [:]
        for reference in object["cellReferences"] as? [[String: Any]] ?? [] {
            if let label = reference["label"] as? String, let endpoint = reference["endpoint"] as? String {
                labelToEndpoint[label] = endpoint
            }
        }
        let contractByEndpoint = Dictionary(contracts.map { ($0.endpoint, $0) }, uniquingKeysWith: { first, _ in first })
        var keypaths: [String] = []
        if let skeleton = object["skeleton"] { collectKeypaths(skeleton, insideRow: false, into: &keypaths) }

        var unknown: [String] = []
        for keypath in keypaths {
            guard let dot = keypath.firstIndex(of: "."), let endpoint = labelToEndpoint[String(keypath[..<dot])],
                  let contract = contractByEndpoint[endpoint] else { continue }
            let rest = String(keypath[keypath.index(after: dot)...])
            let known = contract.keys.contains { rest == $0.keypath || rest.hasPrefix($0.keypath + ".") }
            if !known { unknown.append(keypath) }
        }
        let unchecked = Set(labelToEndpoint.values).subtracting(contractByEndpoint.keys).sorted()
        return Verdict(report: report, unknownKeypaths: Array(Set(unknown)).sorted(), uncheckedEndpoints: unchecked)
    }

    private static func collectKeypaths(_ node: Any, insideRow: Bool, into keypaths: inout [String]) {
        if let object = node as? [String: Any] {
            for (key, value) in object {
                if key == "flowElementSkeleton" {
                    collectKeypaths(value, insideRow: true, into: &keypaths)
                } else if keypathFields.contains(key), let keypath = value as? String {
                    if !insideRow { keypaths.append(keypath) }
                } else {
                    collectKeypaths(value, insideRow: insideRow, into: &keypaths)
                }
            }
        } else if let list = node as? [Any] {
            for value in list { collectKeypaths(value, insideRow: insideRow, into: &keypaths) }
        }
    }

    // MARK: - Correcting itself

    public enum Step: Equatable, Sendable {
        /// Show the proposal: the check is clean.
        case show
        /// Send `message` back to the model and try again.
        case retry(message: String)
        /// The same findings came back: show the proposal with them.
        case stopRepeated
    }

    /// Decides what follows a checked proposal. `earlier` holds the
    /// signatures of the attempts before this one for the same question.
    public static func next(after verdict: Verdict, earlier: [[String]]) -> Step {
        if verdict.passed { return .show }
        if earlier.contains(verdict.signature) { return .stopRepeated }
        return .retry(message: correction(for: verdict))
    }

    /// Decides what follows a reply that could not be read. The same parse
    /// error twice stops, like the same findings twice.
    public static func next(after error: ParseError, earlier: [ParseError]) -> Step {
        if earlier.contains(error) { return .stopRepeated }
        return .retry(message: "Svaret kunne ikke leses (\(describe(error))). Svar med nøyaktig ett JSON-objekt i formatet fra instruksjonene.")
    }

    /// The findings, as the model is asked to fix them.
    public static func correction(for verdict: Verdict) -> String {
        var lines = ["Forslaget har funn. Rett dem i et nytt forslag, og behold resten:"]
        for finding in verdict.report.findings {
            lines.append("- \(finding.path.isEmpty ? "fila" : finding.path): \(finding.message)")
        }
        for keypath in verdict.unknownKeypaths {
            lines.append("- \(keypath): cellen har ingen slik nøkkel. Bruk en nøkkel fra kontrakten, eller si at det ikke går.")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Helpers

    static func describe(_ error: ParseError) -> String {
        switch error {
        case .noJSONObject: return "fant ikke noe JSON-objekt"
        case .unknownKind(let kind): return "ukjent kind «\(kind)»"
        case .missingField(let field): return "mangler \(field)"
        }
    }

    private static func nonEmpty(_ value: Any?) -> String? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    /// The first balanced `{…}` in the text that parses as a JSON object.
    static func firstJSONObject(in text: String) -> [String: Any]? {
        let scalars = Array(text.unicodeScalars)
        var start = 0
        while let open = scalars[start...].firstIndex(of: "{") {
            var depth = 0, inString = false, escaped = false
            var index = open
            while index < scalars.count {
                let c = scalars[index]
                if inString {
                    if escaped { escaped = false } else if c == "\\" { escaped = true } else if c == "\"" { inString = false }
                } else if c == "\"" { inString = true }
                else if c == "{" { depth += 1 }
                else if c == "}" {
                    depth -= 1
                    if depth == 0 {
                        var view = String.UnicodeScalarView()
                        view.append(contentsOf: scalars[open...index])
                        if let object = (try? JSONSerialization.jsonObject(with: Data(String(view).utf8))) as? [String: Any] {
                            return object
                        }
                        break
                    }
                }
                index += 1
            }
            start = open + 1
        }
        return nil
    }
}
