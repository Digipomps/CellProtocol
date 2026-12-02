// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
import CellBaseTestSupport
@_spi(Testing) @testable import CellBase

// The vault cell's contract file is what the running cell reports, and every
// fixture under `Fixtures/contract/` is one call through the cell's own key:
// `{cell, key, method, requester, payload, expect, reasonCode}` plus `given`,
// the phase the group is in when the call is made. Identities and keys are
// generated per test, so a fixture names a requester by role and writes what
// depends on a key as a `$placeholder` (Fixtures/README.md).

/// Plain JSON as a fixture file holds it.
private indirect enum FixtureJSON: Decodable, Equatable {
    case null
    case bool(Bool)
    case integer(Int)
    case number(Double)
    case string(String)
    case list([FixtureJSON])
    case object([String: FixtureJSON])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .integer(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([FixtureJSON].self) {
            self = .list(value)
        } else {
            self = .object(try container.decode([String: FixtureJSON].self))
        }
    }

    var text: String? {
        if case .string(let text) = self { return text }
        return nil
    }
}

private struct VaultContractFixture {
    static let fields: Set<String> = ["cell", "key", "method", "requester", "payload", "expect", "reasonCode", "given"]
    static let phases = ["awaitingGenesis", "ready", "stopped"]

    var file: String
    var cell: String
    var key: String
    var method: String
    var requester: String
    var payload: FixtureJSON
    var expect: String
    var reasonCode: String?
    var given: String

    /// `<cell>.<key>:<method>`, as the contract file lists an operation.
    var operation: String { "\(cell).\(key):\(method)" }
}

private enum VaultFixtureOutcome {
    case accepted(ValueType?)
    case refused(String)
}

final class OrganizationVaultCellContractFixtureTests: GroupVaultCellTestCase {
    private static let contractFile = "organization-vault-cell.contract.json"
    private static let requiredNegativeKinds = ["wrong-payload-shape", "unknown-key", "missing-grant"]
    private static let stopReason = "Kontraktprøve: gruppa stoppes."

    /// What one run of fixtures has in hand: who the role names are, and
    /// what the calls so far produced.
    private struct Run {
        var parties: Parties
        var definition: GroupDefinition
        var cell: OrganizationVaultCell
        var requesters: [String: Identity]
        /// Identities a payload may name and nobody acts as.
        var subjects: [String: Identity]
        var lastProposal: OrganizationActionProposal?
        var lastPayload: Data?
    }

    // MARK: Files

    private func jsonObject(_ name: String) throws -> [String: Any] {
        let data = try Data(contentsOf: FixtureGroup.fixtureURL(name))
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any], "\(name) is not a JSON object")
    }

    /// Sorted, indented JSON text. A value that is not a list or an object
    /// is written as the one element of a list.
    private func pretty(_ value: Any) throws -> String {
        let top: Any = (value is [Any] || value is [String: Any]) ? value : [value]
        return String(
            decoding: try JSONSerialization.data(
                withJSONObject: top, options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
            ),
            as: UTF8.self
        )
    }

    /// The fixtures of one folder, in file-name order.
    private func fixtures(_ folder: String) throws -> [VaultContractFixture] {
        let directory = FixtureGroup.fixtureURL("contract").appendingPathComponent(folder)
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasSuffix(".json") }
            .sorted()
        var result: [VaultContractFixture] = []
        for name in names {
            let data = try Data(contentsOf: directory.appendingPathComponent(name))
            guard case .object(let object) = try JSONDecoder().decode(FixtureJSON.self, from: data) else {
                throw GroupEntityTestFailure(what: "\(folder)/\(name) is not a JSON object")
            }
            XCTAssertEqual(Set(object.keys), VaultContractFixture.fields, "\(folder)/\(name) has other fields than a fixture has")
            guard let cell = object["cell"]?.text, let key = object["key"]?.text,
                  let method = object["method"]?.text, let requester = object["requester"]?.text,
                  let expect = object["expect"]?.text, let given = object["given"]?.text,
                  let payload = object["payload"], let reason = object["reasonCode"] else {
                throw GroupEntityTestFailure(what: "\(folder)/\(name) lacks a field or holds one of the wrong type")
            }
            // Fixtures of other cells may share the folders; this suite runs
            // the vault cell's.
            guard cell == OrganizationVaultCellContract.label else { continue }
            XCTAssertTrue(["get", "set"].contains(method), "\(name): unknown method \(method)")
            XCTAssertTrue(VaultContractFixture.phases.contains(given), "\(name): unknown phase \(given)")
            XCTAssertTrue(name.hasPrefix(cell + ".") || name.contains("-" + cell + "."), "\(name) is not named after its cell")
            result.append(VaultContractFixture(
                file: "\(folder)/\(name)",
                cell: cell,
                key: key,
                method: method,
                requester: requester,
                payload: payload,
                expect: expect,
                reasonCode: reason.text,
                given: given
            ))
            if reason != .null {
                XCTAssertNotNil(reason.text, "\(name): reasonCode is neither a string nor null")
            }
        }
        return result
    }

    // MARK: What the cell says about itself

    /// `open`: answered before an Agreement exists. `agreement`: granted by
    /// the cell's template. `ownerProof`: no grant covers it.
    private func access(to key: String, _ permission: String, on cell: GeneralCell) async -> String {
        if await cell.validateCellSpecificAccess(permission, at: key, for: Identity()) {
            return "open"
        }
        let granted = cell.agreementTemplate.grants.contains {
            $0.keypath == key && $0.permission.permissionString == permission
        }
        return granted ? "agreement" : "ownerProof"
    }

    private func operationRows(
        _ method: String,
        of cell: GeneralCell,
        manifest: ExploreManifest
    ) async -> [[String: Any]] {
        var rows: [[String: Any]] = []
        for operation in manifest.operations.filter({ $0.method == method }).sorted(by: { $0.key < $1.key }) {
            var row: [String: Any] = [
                "keypath": operation.key,
                "permissions": operation.permissions,
                "returns": operation.returnType,
            ]
            if method == "set" {
                row["expects"] = operation.inputType
            }
            let permission = operation.permissions.first ?? ""
            row["access"] = await access(to: operation.key, permission, on: cell)
            rows.append(row)
        }
        return rows
    }

    private func templateSection(of cell: GeneralCell) throws -> [String: Any] {
        var conditions: [[String: Any]] = []
        for condition in cell.agreementTemplate.conditions {
            let lookup = try XCTUnwrap(condition as? LookupCondition, "the template has a condition that is not a lookup")
            let encoded = try XCTUnwrap(
                try JSONSerialization.jsonObject(with: try JSONEncoder().encode(lookup)) as? [String: Any]
            )
            conditions.append([
                "keypath": lookup.keypath,
                "expectedValue": try XCTUnwrap(encoded["expectedValue"]),
            ])
        }
        let grants: [[String: String]] = cell.agreementTemplate.grants
            .sorted { $0.keypath < $1.keypath }
            .map { ["keypath": $0.keypath, "permission": $0.permission.permissionString] }
        return [
            "admission": cell.agreementAdmissionPolicy.rawValue,
            "conditions": conditions,
            "grants": grants,
        ]
    }

    private func assertSection(
        _ name: String,
        in contract: [String: Any],
        is actual: Any,
        line: UInt = #line
    ) throws {
        let found = try pretty(actual)
        guard let stated = contract[name] else {
            return XCTFail("\(Self.contractFile) has no \(name). The cell:\n\(found)", line: line)
        }
        let expected = try pretty(stated)
        XCTAssertEqual(expected, found, "\(Self.contractFile): \(name) is not what the cell reports. The cell:\n\(found)", line: line)
    }

    static let vaultCellNamePlaceholder = "$vaultCellName"
    static let ownerContextPlaceholder = "$ownerContext"

    func testContractFileMatchesTheExploreManifest() async throws {
        let parties = try await makeParties()
        let definition = try makeDefinition(parties)
        let cell = try await startFresh(definition)
        let contract = try jsonObject(Self.contractFile)
        let manifest = try await cell.exploreManifest(requester: parties.cellOwner)

        // The file names no group: the cell's name and its owner context are
        // placeholders, so the same file is the contract of any group's
        // vault cell.
        try assertSection("cell", in: contract, is: [
            "name": Self.vaultCellNamePlaceholder,
            "type": manifest.cellType,
            "module": "CellBase (CellProtocol)",
            "endpoint": "cell:///\(Self.vaultCellNamePlaceholder)",
            "sourceFile": "Sources/CellBase/Organization/GroupEntity/OrganizationVaultCell.swift",
            "ownerIdentityDomain": Self.ownerContextPlaceholder,
            "scope": "scaffoldUnique",
            "persistancy": "persistant",
        ])
        let contractText = String(decoding: try Data(contentsOf: FixtureGroup.fixtureURL(Self.contractFile)), as: UTF8.self)
        for groupData in [
            definition.names.vault, definition.names.group, definition.anchor.id, definition.anchor.ownerContext,
            definition.anchor.custodianContext, definition.displayName,
        ] {
            XCTAssertFalse(
                contractText.contains(groupData), "\(Self.contractFile) names the fixture group: \(groupData)")
        }
        // With the placeholders filled in from a definition, the section is
        // what this group's cell is registered as (asserted further down).
        let section = try XCTUnwrap(contract["cell"] as? [String: String])
        func filled(_ key: String) -> String? {
            section[key]?
                .replacingOccurrences(of: Self.vaultCellNamePlaceholder, with: definition.names.vault)
                .replacingOccurrences(of: Self.ownerContextPlaceholder, with: definition.anchor.ownerContext)
        }
        XCTAssertEqual(filled("name"), definition.names.vault)
        XCTAssertEqual(filled("endpoint"), FixtureGroup.vaultEndpoint)
        XCTAssertEqual(filled("ownerIdentityDomain"), definition.anchor.ownerContext)
        XCTAssertEqual(manifest.cellType, "OrganizationVaultCell")
        try assertSection("referenceLabel", in: contract, is: OrganizationVaultCellContract.label)
        try assertSection("agreementTemplate", in: contract, is: try templateSection(of: cell))
        let getRows = await operationRows("get", of: cell, manifest: manifest)
        try assertSection("get", in: contract, is: getRows)
        let setRows = await operationRows("set", of: cell, manifest: manifest)
        try assertSection("set", in: contract, is: setRows)
        try assertSection("stateFields", in: contract, is: [
            "refused": OrganizationVaultCell.StateField.refusedFields.sorted(),
            "operate": OrganizationVaultCell.OperateField.stateFields.sorted(),
            "testHostOnly": [OrganizationVaultCell.StateField.testHost],
        ])
        try assertSection("flowTopics", in: contract, is: [
            OrganizationVaultCell.resumedTopic, OrganizationVaultCell.stoppedTopic,
        ].sorted())
        try assertSection("refusalCodes", in: contract, is: GroupEntityRefusal.allCases.map(\.rawValue).sorted())
        let fixedErrors: [OrganizationVaultCellError] = [
            .notReady(nil), .stopped, .persistenceUnavailable, .retry, .stopNotRecorded,
        ]
        try assertSection("errorCodes", in: contract, is: fixedErrors.map(\.reasonCode).sorted())

        // What the file says is what the contract enum says.
        XCTAssertEqual(
            Set(manifest.operations.map { "\($0.method):\($0.key)" }),
            Set(
                (OrganizationVaultCellContract.ownerOnlyReads.map { "get:\($0)" })
                    + OrganizationVaultCellContract.ownerOnlyMutations.map { "set:\($0)" }
                    + [
                        "get:\(OrganizationVaultCellContract.operatorAdmission)",
                        "get:\(OrganizationVaultCellContract.operateState)",
                        "set:\(OrganizationVaultCellContract.operateStop)",
                        "set:\(OrganizationVaultCellContract.operateResume)",
                    ]
            )
        )
        // The template grants the operator keys and nothing else.
        XCTAssertEqual(
            Set(cell.agreementTemplate.grants.map(\.keypath)), Set(OrganizationVaultCellContract.operatorKeys))

        // The cell is registered as the file says: the resolve carries the
        // name, and the owner is the identity of the stated context.
        let owner = try await cell.getOwner(requester: parties.cellOwner)
        XCTAssertEqual(owner.uuid, parties.cellOwner.uuid)
        let resolved = try await resolver.cellAtEndpoint(endpoint: FixtureGroup.vaultEndpoint, requester: parties.cellOwner)
        XCTAssertTrue(resolved === cell)
        let policy = await resolver.resolveOwnerPolicy(named: definition.names.vault)
        XCTAssertEqual(policy, .strict)
    }

    // MARK: Running a fixture

    /// The operations the contract file lists, as `<cell>.<key>:<method>`.
    private func contractOperations() throws -> Set<String> {
        var operations = Set<String>()
        let contract = try jsonObject(Self.contractFile)
        for method in ["get", "set"] {
            let rows = try XCTUnwrap(contract[method] as? [[String: Any]], "\(Self.contractFile) has no \(method) list")
            for row in rows {
                operations.insert(
                    "\(OrganizationVaultCellContract.label).\(try XCTUnwrap(row["keypath"] as? String)):\(method)")
            }
        }
        return operations
    }

    private func identity(named name: String, in run: Run, _ fixture: VaultContractFixture) throws -> Identity {
        if let found = run.requesters[name] ?? run.subjects[name] {
            return found
        }
        throw GroupEntityTestFailure(what: "\(fixture.file): nobody is called \(name) in this run")
    }

    /// A fixture's payload as the value the cell is given. A string that
    /// starts with `$` stands for something only the run knows.
    private func resolved(_ json: FixtureJSON, _ fixture: VaultContractFixture, _ run: Run) async throws -> ValueType {
        switch json {
        case .null: return .null
        case .bool(let value): return .bool(value)
        case .integer(let value): return .integer(value)
        case .number(let value): return .float(value)
        case .list(let values):
            var list: [ValueType] = []
            for element in values {
                list.append(try await resolved(element, fixture, run))
            }
            return .list(list)
        case .object(let fields):
            var object: Object = [:]
            for (key, field) in fields {
                object[key] = try await resolved(field, fixture, run)
            }
            return .object(object)
        case .string(let text):
            guard text.hasPrefix("$") else { return .string(text) }
            return try await placeholder(text, fixture, run)
        }
    }

    private func placeholder(_ text: String, _ fixture: VaultContractFixture, _ run: Run) async throws -> ValueType {
        let parts = text.dropFirst().split(separator: ":", maxSplits: 1).map(String.init)
        let (name, argument) = (parts[0], parts.count > 1 ? parts[1] : "")
        switch name {
        case "sealJSON":
            return .data(try await sealJSON(run.definition, signedBy: run.parties.founders))
        case "descriptorData":
            return .data(try descriptorData(try identity(named: argument, in: run, fixture)))
        case "data":
            return .data(Data(argument.utf8))
        case "bundleJSON":
            let proposal = try XCTUnwrap(run.lastProposal, "\(fixture.file): the vault has built no proposal")
            return .data(try await bundleJSON(proposal, approvedBy: [try XCTUnwrap(run.parties.founders.first)]))
        case "payloadJSON":
            return .data(try XCTUnwrap(run.lastPayload, "\(fixture.file): the vault has built no payload"))
        default:
            throw GroupEntityTestFailure(what: "\(fixture.file): unknown placeholder \(text)")
        }
    }

    /// Makes the call the fixture describes, through the cell's own key and
    /// as the requester it names.
    private func call(_ fixture: VaultContractFixture, _ run: inout Run) async throws -> VaultFixtureOutcome {
        guard let requester = run.requesters[fixture.requester] else {
            throw GroupEntityTestFailure(what: "\(fixture.file): no requester \(fixture.requester) in this run")
        }
        let payload = try await resolved(fixture.payload, fixture, run)
        do {
            let answer: ValueType?
            if fixture.method == "get" {
                answer = try await run.cell.get(keypath: fixture.key, requester: requester)
            } else {
                answer = try await run.cell.set(keypath: fixture.key, value: payload, requester: requester)
            }
            if answer == .string("denied") {
                return .refused("denied")
            }
            if case .object(let object)? = answer,
               case .data(let proposalJSON)? = object[OrganizationVaultCell.ActionField.proposalJSON],
               let proposal = try? JSONDecoder().decode(OrganizationActionProposal.self, from: proposalJSON) {
                run.lastProposal = proposal
                if case .data(let payloadJSON)? = object[OrganizationVaultCell.ActionField.payloadJSON] {
                    run.lastPayload = payloadJSON
                }
            }
            return .accepted(answer)
        } catch CellAuthorizationError.denied(let decision) {
            return .refused(decision.reasonCode ?? "denied")
        } catch let error as OrganizationVaultCellError {
            return .refused(error.reasonCode)
        } catch {
            return .refused("error: \(error)")
        }
    }

    /// A node with the fixture group's vault cell, not yet created, the node
    /// owner holding the operator's contract on it, and a stranger.
    private func makeRun() async throws -> Run {
        let parties = try await makeParties()
        let definition = try makeDefinition(parties)
        let cell = try await startFresh(definition)
        let operatorIdentity = try XCTUnwrap(nodeOwner)
        let request = operatorRequest(for: cell, grants: Self.operateGrants)
        request.signatories = [operatorIdentity]
        let operatorContract = await cell.addAgreement(request, for: operatorIdentity)
        XCTAssertEqual(operatorContract, .signed)
        return Run(
            parties: parties,
            definition: definition,
            cell: cell,
            requesters: [
                "founder": try XCTUnwrap(parties.founders.first),
                "cellOwner": parties.cellOwner,
                "nodeOwner": operatorIdentity,
                "stranger": try await identity("stranger"),
            ],
            subjects: [
                "student": try await identity("student:ada"),
                "supervisor": try await identity("supervisor:alan"),
            ]
        )
    }

    private func phase(_ run: Run) async throws -> ValueType? {
        try await vaultState(run.cell, as: run.parties.cellOwner)[OrganizationVaultCell.StateField.phase]
    }

    private func schema(_ field: String, for fixture: VaultContractFixture, in manifest: ExploreManifest) -> ValueType? {
        let operation = manifest.operations.first { $0.key == fixture.key && $0.method == fixture.method }
        guard case .object(let contract)? = operation?.contract else { return nil }
        return contract[field]
    }

    // MARK: Positive fixtures

    func testPositiveFixturesAreAccepted() async throws {
        let all = try fixtures("positive")
        let listed = try contractOperations()
        var run = try await makeRun()
        let manifest = try await run.cell.exploreManifest(requester: run.parties.cellOwner)
        var problems: [String] = []

        for given in VaultContractFixture.phases {
            if given == "ready" {
                // The fixtures before this one created the group.
                let reached = try await phase(run)
                XCTAssertEqual(reached, .string("ready"), "the awaitingGenesis fixtures did not create the group")
            }
            if given == "stopped" {
                XCTAssertNotNil(run.cell.stopRecord, "the ready fixtures did not stop the vault")
            }
            for fixture in all where fixture.given == given {
                XCTAssertEqual(fixture.expect, "accepted", "\(fixture.file) is not a positive fixture")
                XCTAssertNil(fixture.reasonCode, "\(fixture.file): an accepted call has no reason code")
                XCTAssertTrue(listed.contains(fixture.operation), "\(fixture.file): \(fixture.operation) is not in the contract file")
                if fixture.method == "set", fixture.payload != .null {
                    let payload = try await resolved(fixture.payload, fixture, run)
                    let report = ExploreContractValidator.validate(
                        value: payload, against: schema(ExploreContract.Field.input, for: fixture, in: manifest)
                    )
                    if report.ok == false {
                        problems.append("\(fixture.file): the payload is not what the contract takes: \(report.issues)")
                    }
                }
                switch try await call(fixture, &run) {
                case .refused(let code):
                    problems.append("\(fixture.file): refused with \(code)")
                case .accepted(let answer):
                    let report = ExploreContractValidator.validate(
                        value: answer, against: schema(ExploreContract.Field.returns, for: fixture, in: manifest)
                    )
                    if report.ok == false {
                        problems.append("\(fixture.file): the answer is not what the contract states: \(report.issues)")
                    }
                }
            }
        }
        XCTAssertTrue(problems.isEmpty, problems.joined(separator: "\n"))

        // Every operation in the contract file has a call that is accepted.
        let covered = Set(all.map(\.operation))
        XCTAssertEqual(listed.subtracting(covered).sorted(), [], "operations without a positive fixture")

        // The calls did what they say: the group exists, one role was
        // issued, and the vault was stopped and then resumed by the last two.
        let state = try await vaultState(run.cell, as: run.parties.cellOwner)
        XCTAssertEqual(state[OrganizationVaultCell.StateField.phase], .string("ready"))
        XCTAssertEqual(state[OrganizationVaultCell.StateField.issuedCount], .integer(1))
        XCTAssertEqual(state[OrganizationVaultCell.StateField.journalCount], .integer(2))
        XCTAssertEqual(state[OrganizationVaultCell.StateField.stopped], .bool(false))
        XCTAssertNil(try ledgerStop())
        let ledger = try XCTUnwrap(shelf.ledger)
        guard case .verified(let view) = ledger.read(nodeKey: try descriptor(nodeOwner)) else {
            return XCTFail("the node ledger does not verify")
        }
        XCTAssertNotNil(view.group(run.definition.anchor), "the stop and the resume are in the node ledger")
    }

    // MARK: Negative fixtures

    func testNegativeFixturesAreRefusedWithTheStatedReasonCode() async throws {
        let all = try fixtures("negative")
        let listed = try contractOperations()
        var run = try await makeRun()
        var problems: [String] = []

        // The three kinds the standard package asks for.
        for kind in Self.requiredNegativeKinds {
            XCTAssertTrue(
                all.contains { $0.file.hasPrefix("negative/\(OrganizationVaultCellContract.label).\(kind).") },
                "no negative fixture of kind \(kind)"
            )
        }

        for given in VaultContractFixture.phases {
            switch given {
            case "ready":
                // Nothing before this created the group.
                let before = try await phase(run)
                XCTAssertEqual(before, .string("awaitingGenesis"), "a refused call created the group")
                try await createGroup(in: run.cell, definition: run.definition, parties: run.parties)
            case "stopped":
                let journal = try await vaultState(run.cell, as: run.parties.cellOwner)[Field.journalCount]
                XCTAssertEqual(journal, .integer(1), "a refused call had the vault sign")
                XCTAssertNil(run.cell.stopRecord, "a refused call stopped the vault")
                try await requestStop(on: run.cell, as: try XCTUnwrap(nodeOwner), reason: Self.stopReason)
            default:
                break
            }
            for fixture in all where fixture.given == given {
                XCTAssertEqual(fixture.expect, "refused", "\(fixture.file) is not a negative fixture")
                let stated = try XCTUnwrap(fixture.reasonCode, "\(fixture.file) states no reason code")
                let unknownKey = fixture.file.contains(".unknown-key.")
                XCTAssertEqual(
                    listed.contains(fixture.operation), unknownKey == false,
                    "\(fixture.file): \(fixture.operation) is \(unknownKey ? "" : "not ")in the contract file"
                )
                switch try await call(fixture, &run) {
                case .accepted(let answer):
                    problems.append("\(fixture.file): accepted, answered \(String(describing: answer))")
                case .refused(let code):
                    if code != stated {
                        problems.append("\(fixture.file): refused with \(code), the fixture says \(stated)")
                    }
                }
            }
        }
        XCTAssertTrue(problems.isEmpty, problems.joined(separator: "\n"))

        // Nothing was proposed, signed or lifted on the way.
        let state = try await vaultState(run.cell, as: run.parties.cellOwner)
        XCTAssertEqual(state[Field.journalCount], .integer(1))
        XCTAssertEqual(state[Field.stopped], .bool(true))
        XCTAssertNotNil(run.cell.stopRecord)
        XCTAssertNotNil(try ledgerStop())
    }
}
