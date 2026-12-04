// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
import CellBaseTestSupport
@_spi(Testing) @_spi(CellRuntimeRecovery) @testable import CellBase

// test.cell.contract-fixtures: the contract file says what the group cell
// answers, and the cell is held to it. The file is compared with what the
// cell reports about itself (its Explore manifest and its Agreement
// template), every positive fixture is a call the cell accepts and answers in
// the shape its contract states, and every negative fixture is a call the
// cell refuses with the reason code the fixture names. The vault cell's
// fixtures in the same folders are OrganizationVaultCellContractFixtureTests'.
//
// A fixture is `{cell, key, method, requester, payload, expect, reasonCode}`
// plus `given`, the phase the group is in when the call is made. Identities
// and keys are generated per test, so a fixture names a requester by role and
// writes what depends on a key as a `$placeholder` (Fixtures/README.md).

/// Plain JSON as a fixture file holds it.
private indirect enum JSONValue: Decodable, Equatable {
    case null
    case bool(Bool)
    case integer(Int)
    case number(Double)
    case string(String)
    case list([JSONValue])
    case object([String: JSONValue])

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
        } else if let value = try? container.decode([JSONValue].self) {
            self = .list(value)
        } else {
            self = .object(try container.decode([String: JSONValue].self))
        }
    }

    var text: String? {
        if case .string(let text) = self { return text }
        return nil
    }
}

private struct ContractFixture {
    static let fields: Set<String> = ["cell", "key", "method", "requester", "payload", "expect", "reasonCode", "given"]
    static let phases = ["awaitingGenesis", "ready", "stopped"]

    var file: String
    var cell: String
    var key: String
    var method: String
    var requester: String
    var payload: JSONValue
    var expect: String
    var reasonCode: String?
    var given: String

    /// `<cell>.<key>:<method>`, as the contract files list an operation.
    var operation: String { "\(cell).\(key):\(method)" }
}

private enum FixtureOutcome {
    case accepted(ValueType?)
    case refused(String)
}

/// What one run of fixtures has in hand: who the role names are, and what
/// the calls so far produced.
private struct FixtureRun {
    var stage: GroupEntityCellTestCase.GroupStage
    var requesters: [String: Identity]
    /// Identities a payload may name and nobody acts as.
    var subjects: [String: Identity]
    var lastGroupProposal: OrganizationActionProposal?
    /// What each accepted call answered, by fixture file.
    var answers: [String: ValueType?] = [:]
}

final class GroupEntityContractFixtureTests: GroupEntityCellTestCase {
    private static let contractFile = "group-entity-cell.contract.json"
    /// The cells whose fixtures share the folders. Each suite runs its own;
    /// the membership cell's are GroupMembershipCellContractFixtureTests'.
    private static let cells = [
        GroupEntityContract.label, OrganizationVaultCellContract.label, GroupMembershipContract.label,
    ]
    private static let requiredNegativeKinds = ["wrong-payload-shape", "unknown-key", "missing-grant"]
    static let groupCellNamePlaceholder = "$groupCellName"
    static let ownerContextPlaceholder = "$ownerContext"
    static let purposePrefixPlaceholder = "$purposePrefix"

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

    /// The group cell's fixtures of one folder, in file-name order.
    private func fixtures(_ folder: String) throws -> [ContractFixture] {
        let directory = FixtureGroup.fixtureURL("contract").appendingPathComponent(folder)
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasSuffix(".json") }
            .sorted()
        var result: [ContractFixture] = []
        for name in names {
            let data = try Data(contentsOf: directory.appendingPathComponent(name))
            guard case .object(let object) = try JSONDecoder().decode(JSONValue.self, from: data) else {
                throw GroupEntityTestFailure(what: "\(folder)/\(name) is not a JSON object")
            }
            XCTAssertEqual(Set(object.keys), ContractFixture.fields, "\(folder)/\(name) has other fields than a fixture has")
            guard let cell = object["cell"]?.text, let key = object["key"]?.text,
                  let method = object["method"]?.text, let requester = object["requester"]?.text,
                  let expect = object["expect"]?.text, let given = object["given"]?.text,
                  let payload = object["payload"], let reason = object["reasonCode"] else {
                throw GroupEntityTestFailure(what: "\(folder)/\(name) lacks a field or holds one of the wrong type")
            }
            XCTAssertTrue(Self.cells.contains(cell), "\(name): unknown cell \(cell)")
            XCTAssertTrue(name.hasPrefix(cell + ".") || name.contains("-" + cell + "."), "\(name) is not named after its cell")
            guard cell == GroupEntityContract.label else { continue }
            XCTAssertTrue(["get", "set"].contains(method), "\(name): unknown method \(method)")
            XCTAssertTrue(ContractFixture.phases.contains(given), "\(name): unknown phase \(given)")
            if reason != .null {
                XCTAssertNotNil(reason.text, "\(name): reasonCode is neither a string nor null")
            }
            result.append(ContractFixture(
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

    func testContractFileMatchesTheExploreManifest() async throws {
        let stage = try await makeGroupStage()
        let definition = stage.definition
        let contract = try jsonObject(Self.contractFile)
        let manifest = try await stage.group.exploreManifest(requester: stage.cellOwner)

        // The file names no group: the cell's name, its owner context and
        // the purpose prefix are placeholders, so the same file is the
        // contract of any group's cell.
        try assertSection("cell", in: contract, is: [
            "name": Self.groupCellNamePlaceholder,
            "type": manifest.cellType,
            "module": "CellBase (CellProtocol)",
            "endpoint": "cell:///\(Self.groupCellNamePlaceholder)",
            "sourceFile": "Sources/CellBase/Organization/GroupEntity/GroupEntityCell.swift",
            "ownerIdentityDomain": Self.ownerContextPlaceholder,
            "scope": "scaffoldUnique",
            "persistancy": "persistant",
        ])
        let contractText = String(decoding: try Data(contentsOf: FixtureGroup.fixtureURL(Self.contractFile)), as: UTF8.self)
        for groupData in [
            definition.names.vault, definition.names.group, definition.anchor.id, definition.anchor.ownerContext,
            definition.anchor.custodianContext, definition.displayName, definition.purposePrefix,
        ] {
            XCTAssertFalse(contractText.contains(groupData), "\(Self.contractFile) names the fixture group: \(groupData)")
        }
        let section = try XCTUnwrap(contract["cell"] as? [String: String])
        func filled(_ key: String) -> String? {
            section[key]?
                .replacingOccurrences(of: Self.groupCellNamePlaceholder, with: definition.names.group)
                .replacingOccurrences(of: Self.ownerContextPlaceholder, with: definition.anchor.ownerContext)
        }
        XCTAssertEqual(filled("name"), definition.names.group)
        XCTAssertEqual(filled("endpoint"), FixtureGroup.endpoint)
        XCTAssertEqual(filled("ownerIdentityDomain"), definition.anchor.ownerContext)
        XCTAssertEqual(manifest.cellType, "GroupEntityCell")
        try assertSection("referenceLabel", in: contract, is: GroupEntityContract.label)
        try assertSection("agreementTemplate", in: contract, is: try templateSection(of: stage.group))
        let getRows = await operationRows("get", of: stage.group, manifest: manifest)
        try assertSection("get", in: contract, is: getRows)
        let setRows = await operationRows("set", of: stage.group, manifest: manifest)
        try assertSection("set", in: contract, is: setRows)
        try assertSection(
            "acceptedPurposes", in: contract,
            is: GroupEntityContract.acceptedPurposes(prefix: Self.purposePrefixPlaceholder).sorted())
        // Filled in, they are the purposes this group's cell takes.
        let purposes = try XCTUnwrap(contract["acceptedPurposes"] as? [String])
        XCTAssertEqual(
            Set(purposes.map { $0.replacingOccurrences(of: Self.purposePrefixPlaceholder, with: definition.purposePrefix) }),
            GroupEntityContract.acceptedPurposes(prefix: definition.purposePrefix))
        try assertSection("stateFields", in: contract, is: [
            "refused": GroupEntityCell.StateField.refusedFields.sorted(),
            "testHostOnly": [GroupEntityCell.StateField.testHost],
        ])
        try assertSection("flowTopics", in: contract, is: [
            GroupEntityCell.genesisCreatedTopic,
            GroupEntityCell.proposalApprovedTopic,
            GroupEntityCell.proposalCreatedTopic,
            GroupEntityCell.proposalExpiredTopic,
            GroupEntityCell.proposalFailedTopic,
            GroupEntityCell.proposalRejectedTopic,
            GroupEntityCell.proposalSignedTopic,
        ].sorted())
        try assertSection("refusalCodes", in: contract, is: GroupEntityRefusal.allCases.map(\.rawValue).sorted())
        // What the file says is what the contract enum says.
        XCTAssertEqual(
            Set(manifest.operations.map { "\($0.method):\($0.key)" }),
            Set(
                (GroupEntityContract.openKeys + GroupEntityContract.readKeys).map { "get:\($0)" }
                    + GroupEntityContract.writeKeys.map { "set:\($0)" }
            )
        )

        // The cell is registered as the file says: the resolve carries the
        // name, and the owner is the identity of the stated context.
        let owner = try await stage.group.getOwner(requester: stage.cellOwner)
        XCTAssertEqual(owner.uuid, stage.cellOwner.uuid)
        let resolved = try await resolver.cellAtEndpoint(endpoint: FixtureGroup.endpoint, requester: stage.cellOwner)
        XCTAssertTrue(resolved === stage.group)
    }

    // MARK: Running a fixture

    /// The operations the contract file lists, as `<cell>.<key>:<method>`.
    private func contractOperations() throws -> Set<String> {
        var operations = Set<String>()
        let contract = try jsonObject(Self.contractFile)
        for method in ["get", "set"] {
            let rows = try XCTUnwrap(contract[method] as? [[String: Any]], "\(Self.contractFile) has no \(method) list")
            for row in rows {
                operations.insert("\(GroupEntityContract.label).\(try XCTUnwrap(row["keypath"] as? String)):\(method)")
            }
        }
        return operations
    }

    private func identity(named name: String, in run: FixtureRun, _ fixture: ContractFixture) throws -> Identity {
        if let found = run.requesters[name] ?? run.subjects[name] {
            return found
        }
        throw GroupEntityTestFailure(what: "\(fixture.file): nobody is called \(name) in this run")
    }

    /// A fixture's payload as the value the cell is given. A string that
    /// starts with `$` stands for something only the run knows.
    private func resolved(_ json: JSONValue, _ fixture: ContractFixture, _ run: FixtureRun) async throws -> ValueType {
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

    private func placeholder(_ text: String, _ fixture: ContractFixture, _ run: FixtureRun) async throws -> ValueType {
        let parts = text.dropFirst().split(separator: ":", maxSplits: 1).map(String.init)
        let (name, argument) = (parts[0], parts.count > 1 ? parts[1] : "")
        let stage = run.stage
        switch name {
        case "sealHash":
            return .string(try stage.definition.expectedSealHash().base64EncodedString())
        case "descriptor":
            return descriptorObject(try descriptor(try identity(named: argument, in: run, fixture)))
        case "data":
            return .data(Data(argument.utf8))
        case "proposalID":
            return .string(try XCTUnwrap(run.lastGroupProposal, "\(fixture.file): no proposal has been created").proposalID)
        case "approvalJSON":
            // Asks the group cell for a nonce first, as an owner's device does.
            let proposal = try XCTUnwrap(run.lastGroupProposal, "\(fixture.file): no proposal has been created")
            let approver = try identity(named: fixture.requester, in: run, fixture)
            let decision: OrganizationApprovalDecision = argument == "reject" ? .reject : .approve
            return .data(try await approvalJSON(
                proposal, by: approver, decision,
                evidence: try await freshAuth(proposal, decision, approver: approver, in: stage.group)
            ))
        case "credentialID":
            let ledger = try await vaultLedger(stage.vault, as: stage.cellOwner)
            let issued = rows(ledger[OrganizationVaultCell.LedgerField.credentials])
            guard case .string(let id)? = issued.first?[OrganizationVaultCell.LedgerField.id] else {
                throw GroupEntityTestFailure(what: "\(fixture.file): no role has been issued")
            }
            return .string(id)
        default:
            throw GroupEntityTestFailure(what: "\(fixture.file): unknown placeholder \(text)")
        }
    }

    /// Makes the call the fixture describes, through the cell's own key and
    /// as the requester it names.
    private func call(_ fixture: ContractFixture, _ run: inout FixtureRun) async throws -> FixtureOutcome {
        guard let requester = run.requesters[fixture.requester] else {
            throw GroupEntityTestFailure(what: "\(fixture.file): no requester \(fixture.requester) in this run")
        }
        let target = run.stage.group
        let payload = try await resolved(fixture.payload, fixture, run)
        do {
            let answer: ValueType?
            if fixture.method == "get" {
                answer = try await target.get(keypath: fixture.key, requester: requester)
            } else {
                answer = try await target.set(keypath: fixture.key, value: payload, requester: requester)
            }
            if answer == .string("denied") {
                return .refused("denied")
            }
            if case .object(let object)? = answer,
               case .data(let proposalJSON)? = object[OrganizationVaultCell.ActionField.proposalJSON],
               let proposal = try? JSONDecoder().decode(OrganizationActionProposal.self, from: proposalJSON) {
                run.lastGroupProposal = proposal
            }
            run.answers[fixture.file] = answer
            return .accepted(answer)
        } catch CellAuthorizationError.denied(let decision) {
            return .refused(decision.reasonCode ?? "denied")
        } catch let error as GroupEntityCellError {
            return .refused(error.reasonCode)
        } catch {
            return .refused("error: \(error)")
        }
    }

    /// A node with both cells of the group, two founders, the node owner,
    /// a stranger and a student the group issues a role to. The first
    /// founder holds the owners' whole contract; the second holds what
    /// `secondFounderGrants` says. The host's recipient directory knows the
    /// student by a reference.
    private func makeRun(
        secondFounderName: String,
        secondFounderGrants: [(keypath: String, permission: String)]
    ) async throws -> FixtureRun {
        let ada = await identity("student:ada", displayName: "Ada Student")
        recipientResolver = StubRecipientResolver(table: ["ADA-1": try descriptor(ada)])
        let stage = try await makeGroupStage(founderNames: ["kjetil", "petter"], create: false)
        let first = await admit(stage.founders[0], to: stage.group)
        XCTAssertEqual(first, .signed)
        let second = await stage.group.addAgreement(
            ownerRequest(for: stage.group, grants: secondFounderGrants), for: stage.founders[1]
        )
        XCTAssertEqual(second, .signed)
        let subjects: [String: Identity] = [
            "researcher": await identity("researcher:grace", displayName: "Grace Forsker"),
            "supervisor": await identity("supervisor:alan", displayName: "Alan Veileder"),
            "newOwner": await identity("owner:ny", displayName: "Ny Eier"),
        ]
        return FixtureRun(
            stage: stage,
            requesters: [
                "founder": stage.founders[0],
                secondFounderName: stage.founders[1],
                "cellOwner": stage.cellOwner,
                "nodeOwner": stage.nodeOwner,
                "stranger": await identity("stranger", displayName: "En fremmed"),
                "student": ada,
            ],
            subjects: subjects
        )
    }

    private func phase(_ run: FixtureRun) async throws -> ValueType? {
        try await vaultState(run.stage.vault, as: run.stage.cellOwner)[OrganizationVaultCell.StateField.phase]
    }

    private func schema(_ field: String, for fixture: ContractFixture, in manifest: ExploreManifest) -> ValueType? {
        let operation = manifest.operations.first { $0.key == fixture.key && $0.method == fixture.method }
        guard case .object(let contract)? = operation?.contract else { return nil }
        return contract[field]
    }

    // MARK: Positive fixtures

    func testPositiveFixturesAreAccepted() async throws {
        let all = try fixtures("positive")
        let listed = try contractOperations()
        var run = try await makeRun(secondFounderName: "secondFounder", secondFounderGrants: Self.ownerGrants)
        let manifest = try await run.stage.group.exploreManifest(requester: run.stage.cellOwner)
        var problems: [String] = []

        for given in ContractFixture.phases {
            if given == "ready" {
                // The fixtures before this one had the first founder sign
                // the seal; the second signs it here, and the group exists.
                _ = try await run.stage.group.set(
                    keypath: GroupEntityContract.genesisCreate,
                    value: .object([Genesis.sealHash: .string(try run.stage.definition.expectedSealHash().base64EncodedString())]),
                    requester: run.stage.founders[1]
                )
                let reached = try await phase(run)
                XCTAssertEqual(reached, .string("ready"), "the awaitingGenesis fixtures did not create the group")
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

        // The calls did what they say: the group exists, one role was issued
        // through the group cell and its holder found it, one proposal was
        // rejected, and the catalogue change waits for the owners.
        let stage = run.stage
        let state = try await vaultState(stage.vault, as: stage.cellOwner)
        XCTAssertEqual(state[OrganizationVaultCell.StateField.phase], .string("ready"))
        XCTAssertEqual(state[OrganizationVaultCell.StateField.issuedCount], .integer(1))
        XCTAssertEqual(state[OrganizationVaultCell.StateField.stopped], .bool(false))
        guard case .object(let mine)?? = run.answers["positive/113-group.credentials.mine.json"] else {
            return XCTFail("credentials.mine answered nothing")
        }
        XCTAssertEqual(rows(mine[GroupEntityCell.CredentialField.credentials]).count, 1)
        let log = try await storedLog(of: stage.group)
        let statuses = log.records.map(\.status)
        XCTAssertEqual(statuses.filter { $0 == .signed }.count, 1)
        XCTAssertEqual(statuses.filter { $0 == .rejected }.count, 1)
        XCTAssertTrue(log.records.contains {
            GroupEntityCell.isCatalogue($0.proposal, anchorID: stage.definition.anchor.id) && $0.status == .pending
        })
        XCTAssertTrue(log.isIntact())
    }

    // MARK: Negative fixtures

    func testNegativeFixturesAreRefusedWithTheStatedReasonCode() async throws {
        let all = try fixtures("negative")
        let listed = try contractOperations()
        var run = try await makeRun(
            secondFounderName: "narrowFounder",
            secondFounderGrants: [(GroupEntityContract.state, "r---")]
        )
        let stage = run.stage
        var problems: [String] = []

        for kind in Self.requiredNegativeKinds {
            XCTAssertTrue(
                all.contains { $0.file.hasPrefix("negative/\(GroupEntityContract.label).\(kind).") },
                "no negative fixture for \(GroupEntityContract.label): \(kind)"
            )
        }

        for given in ContractFixture.phases {
            switch given {
            case "ready":
                // Nothing before this created the group. The founders sign
                // the seal and the vault cell takes it from its owner, as it
                // does from the group cell.
                let before = try await phase(run)
                XCTAssertEqual(before, .string("awaitingGenesis"), "a refused call created the group")
                try await createGroup(in: stage.vault, definition: stage.definition, parties: stage.parties)
            case "stopped":
                let journal = try await vaultJournalCount(stage)
                XCTAssertEqual(journal, .integer(1), "a refused call had the vault sign")
                let records = try await storedRecords(of: stage.group)
                XCTAssertEqual(records, [], "a refused call left a proposal")
                try await requestStop(on: stage.vault, as: stage.nodeOwner, reason: "Kontraktprøve: gruppa stoppes.")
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

        // Nothing was proposed, decided or signed on the way.
        let journal = try await vaultJournalCount(stage)
        XCTAssertEqual(journal, .integer(1))
        let records = try await storedRecords(of: stage.group)
        XCTAssertEqual(records, [])
    }

    /// The records storage holds for the group cell: none when it has
    /// stored no log.
    private func storedRecords(of group: GroupEntityCell) async throws -> [GroupProposalRecord] {
        let stored = try await storedGroupCell(uuid: group.uuid)
        guard let data = stored.persistedLogData else { return [] }
        return try JSONDecoder().decode(GroupProposalLog.self, from: data).records
    }

    // MARK: The sample configuration

    private func withoutElementIDs(_ node: Any) -> Any {
        if let list = node as? [Any] {
            return list.map(withoutElementIDs)
        }
        guard var object = node as? [String: Any] else { return node }
        if object["keypath"] != nil {
            object.removeValue(forKey: "id")
        }
        for (key, value) in object {
            object[key] = withoutElementIDs(value)
        }
        return object
    }

    /// Design §7: the sample exists to show the label binding. It is a test
    /// fixture, not a surface: no discovery and no menu slot.
    func testSampleConfigurationBindsTheGroupCellByItsLabel() async throws {
        var built = CellConfiguration(name: "Informasjonssystemer (kontraktprøve)")
        built.addReference(CellReference(endpoint: FixtureGroup.endpoint, label: GroupEntityContract.label))
        let stateKeys = [GroupState.owners, GroupState.proposals, GroupState.journal]
        var elements = SkeletonElementList()
        elements.append(.Text(SkeletonText(text: "Informasjonssystemer (Ifi, UiO)")))
        for key in stateKeys {
            elements.append(.Visualization(SkeletonVisualization(
                kind: "table",
                keypath: "\(GroupEntityContract.label).\(GroupEntityContract.state).\(key)"
            )))
        }
        built.skeleton = .VStack(SkeletonVStack(elements: elements))

        let file = "group-surface.sample-configuration.json"
        let data = try Data(contentsOf: FixtureGroup.fixtureURL(file))
        let decoded = try JSONDecoder().decode(CellConfiguration.self, from: data)
        XCTAssertNil(decoded.discovery, "the sample is not a surface anyone finds")
        XCTAssertEqual(decoded.cellReferences?.map(\.endpoint), [FixtureGroup.endpoint])
        XCTAssertEqual(decoded.cellReferences?.map(\.label), [GroupEntityContract.label])

        // The file is what the code above builds, and it survives a round
        // trip through the type.
        // The configuration's uuid and each element's id are made anew every
        // time one is built, so the file's are left out of that comparison.
        built.uuid = decoded.uuid
        let expected = try pretty(try JSONSerialization.jsonObject(with: data))
        let fromCode = try pretty(try JSONSerialization.jsonObject(with: try JSONEncoder().encode(built)))
        XCTAssertEqual(
            try pretty(withoutElementIDs(try JSONSerialization.jsonObject(with: try JSONEncoder().encode(built)))),
            try pretty(withoutElementIDs(try JSONSerialization.jsonObject(with: data))),
            "\(file) is not the configuration design §7 builds. Built:\n\(fromCode)"
        )
        let again = try pretty(try JSONSerialization.jsonObject(with: try JSONEncoder().encode(decoded)))
        XCTAssertEqual(again, expected)

        // A keypath of the sample reaches the cell without the label and
        // resolves under the root key `state`, for an owner and nobody else.
        let stage = try await makeGroupStage()
        let stranger = try await identity("stranger")
        let prefix = GroupEntityContract.label + "."
        for key in stateKeys {
            let surfacePath = "\(prefix)\(GroupEntityContract.state).\(key)"
            XCTAssertTrue(fromCode.contains("\"\(surfacePath)\""), "the sample does not read \(surfacePath)")
            let cellPath = String(surfacePath.dropFirst(prefix.count))
            let value = try await stage.group.get(keypath: cellPath, requester: stage.founder)
            guard case .list = value else {
                XCTFail("\(cellPath) did not answer a list: \(value)")
                continue
            }
            await assertDenied("\(cellPath) read by a stranger") {
                try await stage.group.get(keypath: cellPath, requester: stranger)
            }
        }
    }
}
