// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
import CellBaseTestSupport
@_spi(Testing) @_spi(CellRuntimeRecovery) @testable import CellBase

// PDD informasjonssystemer-gruppeentitet, iteration 6, I6-4.
// purpose://candidate.informasjonssystemer-gruppeentitet.access-in-agreement
//
// test.cell.contract-fixtures for the membership cell: the contract file
// `group-membership-cell.contract.json` says what the cell answers, and the
// cell is held to it. Every positive fixture under `contract/positive/` with
// cell `membership` is a call the cell accepts and answers in the shape its
// contract states; every negative one is a call it refuses with the reason
// code the fixture names. The format is the group cell's (Fixtures/README.md).
// Every fixture runs in a ready group whose policy names one moderator (Mia)
// and a member role; a second moderator holds an Agreement with
// `proposals.mine` only, and the holder of a role the owners issued
// (Grace) one with `state` only.

final class GroupMembershipCellContractFixtureTests: GroupEntityCellTestCase {
    private static let contractFile = "group-membership-cell.contract.json"
    private static let fields: Set<String> = ["cell", "key", "method", "requester", "payload", "expect", "reasonCode", "given"]
    private static let phases = ["ready", "stopped"]
    private static let requiredNegativeKinds = ["wrong-payload-shape", "unknown-key", "missing-grant", "wrong-requester"]
    static let cellNamePlaceholder = "$membershipCellName"
    static let ownerContextPlaceholder = "$ownerContext"
    static let purposePrefixPlaceholder = "$purposePrefix"

    private struct Fixture {
        var file: String
        var key: String
        var method: String
        var requester: String
        var payload: Any
        var expect: String
        var reasonCode: String?
        var given: String

        var operation: String { "\(GroupMembershipContract.label).\(key):\(method)" }
    }

    private struct Run {
        var stage: GroupStage
        var cell: GroupMembershipCell
        var requesters: [String: Identity]
        var subjects: [String: Identity]
        var lastProposal: OrganizationActionProposal?
        var ownerProposalID: String
        var roleCredentialID: String
        var answers: [String: ValueType?] = [:]
    }

    // MARK: Files

    private func jsonObject(_ name: String) throws -> [String: Any] {
        let data = try Data(contentsOf: FixtureGroup.fixtureURL(name))
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any], "\(name) is not a JSON object")
    }

    private func pretty(_ value: Any) throws -> String {
        let top: Any = (value is [Any] || value is [String: Any]) ? value : [value]
        return String(
            decoding: try JSONSerialization.data(
                withJSONObject: top, options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]),
            as: UTF8.self)
    }

    /// The membership cell's fixtures of one folder, in file-name order.
    private func fixtures(_ folder: String) throws -> [Fixture] {
        let directory = FixtureGroup.fixtureURL("contract").appendingPathComponent(folder)
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasSuffix(".json") }
            .sorted()
        var result: [Fixture] = []
        for name in names {
            let data = try Data(contentsOf: directory.appendingPathComponent(name))
            let object = try XCTUnwrap(
                try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? [String: Any],
                "\(folder)/\(name) is not a JSON object")
            guard object["cell"] as? String == GroupMembershipContract.label else { continue }
            XCTAssertEqual(Set(object.keys), Self.fields, "\(folder)/\(name) has other fields than a fixture has")
            XCTAssertTrue(
                name.hasPrefix(GroupMembershipContract.label + ".") || name.contains("-" + GroupMembershipContract.label + "."),
                "\(name) is not named after its cell")
            guard let key = object["key"] as? String, let method = object["method"] as? String,
                  let requester = object["requester"] as? String, let expect = object["expect"] as? String,
                  let given = object["given"] as? String, let payload = object["payload"],
                  let reason = object["reasonCode"] else {
                throw GroupEntityTestFailure(what: "\(folder)/\(name) lacks a field or holds one of the wrong type")
            }
            XCTAssertTrue(["get", "set"].contains(method), "\(name): unknown method \(method)")
            XCTAssertTrue(Self.phases.contains(given), "\(name): unknown phase \(given)")
            result.append(Fixture(
                file: "\(folder)/\(name)", key: key, method: method, requester: requester, payload: payload,
                expect: expect, reasonCode: reason as? String, given: given))
        }
        return result
    }

    /// The operations the contract file lists, as `<cell>.<key>:<method>`.
    private func contractOperations() throws -> Set<String> {
        var operations = Set<String>()
        let contract = try jsonObject(Self.contractFile)
        for method in ["get", "set"] {
            let rows = try XCTUnwrap(contract[method] as? [[String: Any]], "\(Self.contractFile) has no \(method) list")
            for row in rows {
                operations.insert("\(GroupMembershipContract.label).\(try XCTUnwrap(row["keypath"] as? String)):\(method)")
            }
        }
        return operations
    }

    // MARK: What the cell says about itself

    private func access(to key: String, _ permission: String, on cell: GeneralCell) async -> String {
        if await cell.validateCellSpecificAccess(permission, at: key, for: Identity()) {
            return "open"
        }
        let granted = cell.agreementTemplate.grants.contains {
            $0.keypath == key && $0.permission.permissionString == permission
        }
        return granted ? "agreement" : "ownerProof"
    }

    private func operationRows(_ method: String, of cell: GeneralCell, manifest: ExploreManifest) async -> [[String: Any]] {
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
            row["access"] = await access(to: operation.key, operation.permissions.first ?? "", on: cell)
            rows.append(row)
        }
        return rows
    }

    private func assertSection(_ name: String, in contract: [String: Any], is actual: Any, line: UInt = #line) throws {
        let found = try pretty(actual)
        guard let stated = contract[name] else {
            return XCTFail("\(Self.contractFile) has no \(name). The cell:\n\(found)", line: line)
        }
        XCTAssertEqual(try pretty(stated), found, "\(Self.contractFile): \(name) is not what the cell reports. The cell:\n\(found)", line: line)
    }

    func testContractFileMatchesTheCell() async throws {
        let stage = try await makeGroupStage()
        let cell = try await membershipCell(stage)
        let definition = stage.definition
        let contract = try jsonObject(Self.contractFile)
        let manifest = try await cell.exploreManifest(requester: stage.cellOwner)

        try assertSection("cell", in: contract, is: [
            "name": Self.cellNamePlaceholder,
            "type": manifest.cellType,
            "module": "CellBase (CellProtocol)",
            "endpoint": "cell:///\(Self.cellNamePlaceholder)",
            "sourceFile": "Sources/CellBase/Organization/GroupEntity/GroupMembershipCell.swift",
            "ownerIdentityDomain": Self.ownerContextPlaceholder,
            "scope": "scaffoldUnique",
            "persistancy": "ephemeral",
        ])
        XCTAssertEqual(manifest.cellType, "GroupMembershipCell")
        let contractText = String(decoding: try Data(contentsOf: FixtureGroup.fixtureURL(Self.contractFile)), as: UTF8.self)
        for groupData in [
            definition.names.vault, definition.names.group, definition.names.membership, definition.anchor.id,
            definition.anchor.ownerContext, definition.displayName, definition.purposePrefix,
        ] {
            XCTAssertFalse(contractText.contains(groupData), "\(Self.contractFile) names the fixture group: \(groupData)")
        }
        let section = try XCTUnwrap(contract["cell"] as? [String: String])
        let name = section["name"]?.replacingOccurrences(of: Self.cellNamePlaceholder, with: definition.names.membership)
        XCTAssertEqual(name, definition.names.membership)
        XCTAssertEqual(
            section["ownerIdentityDomain"]?.replacingOccurrences(of: Self.ownerContextPlaceholder, with: definition.anchor.ownerContext),
            definition.anchor.ownerContext)
        try assertSection("referenceLabel", in: contract, is: GroupMembershipContract.label)

        var conditions: [[String: Any]] = []
        for condition in cell.agreementTemplate.conditions {
            let lookup = try XCTUnwrap(condition as? LookupCondition, "the template has a condition that is not a lookup")
            let encoded = try XCTUnwrap(
                try JSONSerialization.jsonObject(with: try JSONEncoder().encode(lookup)) as? [String: Any])
            conditions.append(["keypath": lookup.keypath, "expectedValue": try XCTUnwrap(encoded["expectedValue"])])
        }
        try assertSection("agreementTemplate", in: contract, is: [
            "admission": cell.agreementAdmissionPolicy.rawValue,
            "conditions": conditions,
            "grants": cell.agreementTemplate.grants
                .sorted { $0.keypath < $1.keypath }
                .map { ["keypath": $0.keypath, "permission": $0.permission.permissionString] },
        ] as [String: Any])
        try assertSection("get", in: contract, is: await operationRows("get", of: cell, manifest: manifest))
        try assertSection("set", in: contract, is: await operationRows("set", of: cell, manifest: manifest))
        try assertSection(
            "acceptedPurposes", in: contract,
            is: GroupMembershipContract.acceptedPurposes(prefix: Self.purposePrefixPlaceholder).sorted())
        try assertSection("actionClasses", in: contract, is: GroupMembershipContract.actionClasses)
        try assertSection("flowTopics", in: contract, is: [String]())
        XCTAssertEqual(
            Set(manifest.operations.map { "\($0.method):\($0.key)" }),
            Set((GroupMembershipContract.openKeys + GroupMembershipContract.readKeys).map { "get:\($0)" }
                + GroupMembershipContract.writeKeys.map { "set:\($0)" }))
        let owner = try await cell.getOwner(requester: stage.cellOwner)
        XCTAssertEqual(owner.uuid, stage.cellOwner.uuid)
    }

    // MARK: Running a fixture

    private func identity(named name: String, in run: Run, _ fixture: Fixture) throws -> Identity {
        if let found = run.requesters[name] ?? run.subjects[name] {
            return found
        }
        throw GroupEntityTestFailure(what: "\(fixture.file): nobody is called \(name) in this run")
    }

    private func resolved(_ json: Any, _ fixture: Fixture, _ run: Run) async throws -> ValueType {
        switch json {
        case is NSNull: return .null
        case let text as String:
            guard text.hasPrefix("$") else { return .string(text) }
            return try await placeholder(text, fixture, run)
        case let list as [Any]:
            var values: [ValueType] = []
            for element in list {
                values.append(try await resolved(element, fixture, run))
            }
            return .list(values)
        case let fields as [String: Any]:
            var object: Object = [:]
            for (key, field) in fields {
                object[key] = try await resolved(field, fixture, run)
            }
            return .object(object)
        default:
            throw GroupEntityTestFailure(what: "\(fixture.file): a payload value of an unknown kind")
        }
    }

    private func placeholder(_ text: String, _ fixture: Fixture, _ run: Run) async throws -> ValueType {
        let parts = text.dropFirst().split(separator: ":", maxSplits: 1).map(String.init)
        let (name, argument) = (parts[0], parts.count > 1 ? parts[1] : "")
        switch name {
        case "descriptor":
            return descriptorObject(try descriptor(try identity(named: argument, in: run, fixture)))
        case "data":
            return .data(Data(argument.utf8))
        case "proposalID":
            return .string(try XCTUnwrap(run.lastProposal, "\(fixture.file): no proposal has been created").proposalID)
        case "ownerProposalID":
            return .string(run.ownerProposalID)
        case "roleCredentialID":
            return .string(run.roleCredentialID)
        case "membershipCredentialID":
            let member = try await signedCredentials(run.stage).values.first {
                $0.credentialSubject[OrganizationRoleCredential.Field.role] == .string(TestRole.member.rawValue)
            }
            return .string(try XCTUnwrap(member, "\(fixture.file): no membership has been signed").id)
        case "approvalJSON":
            // Asks the membership cell for a nonce first, as a moderator's
            // device does.
            let proposal = try XCTUnwrap(run.lastProposal, "\(fixture.file): no proposal has been created")
            let approver = try identity(named: fixture.requester, in: run, fixture)
            let decision: OrganizationApprovalDecision = argument == "reject" ? .reject : .approve
            let issued = try await run.cell.set(
                keypath: GroupMembershipContract.proposalChallenge,
                value: .object([Proposal.proposalID: .string(proposal.proposalID), Proposal.decision: .string(decision.rawValue)]),
                requester: approver)
            guard case .object(let object)? = issued, case .data(let challenge)? = object[Proposal.challenge] else {
                throw GroupEntityTestFailure(what: "\(fixture.file): no challenge was issued")
            }
            return .data(try await approvalJSON(
                proposal, by: approver, decision,
                evidence: evidence(challenge: challenge, approver: approver), role: TestRole.moderator))
        default:
            throw GroupEntityTestFailure(what: "\(fixture.file): unknown placeholder \(text)")
        }
    }

    private enum Outcome {
        case accepted(ValueType?)
        case refused(String)
    }

    private func call(_ fixture: Fixture, _ run: inout Run) async throws -> Outcome {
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

    /// A ready group with one moderator holding the moderators' whole
    /// contract and a second one holding `proposals.mine` only, an owner's
    /// role proposal that waits and a role credential the owners issued.
    private func makeRun() async throws -> Run {
        let narrow = await identity("moderator:nils", displayName: "Nils Moderator")
        let (stage, moderator, cell) = try await makeModeratedStage(otherModerators: [narrow])
        let awaited10 = await admitToMembership(moderator, to: cell)
        XCTAssertEqual(awaited10, .signed)
        let narrowAdmitted = await admitToMembership(narrow, to: cell, grants: [(GroupMembershipContract.proposalsMine, "r---")])
        XCTAssertEqual(narrowAdmitted, .signed)
        let awaited11 = await admit(stage.founder, to: stage.group)
        XCTAssertEqual(awaited11, .signed)
        let student = await identity("student:ada", displayName: "Ada Student")
        let researcher = await identity("researcher:grace", displayName: "Grace Forsker")
        let roleCredentialID = try await issueRoleThroughTheGroup(stage, to: researcher)
        // A holder of the role the owners issued signs for its own roles.
        let holderAdmitted = await admitToMembership(researcher, to: cell, grants: [(GroupMembershipContract.state, "r---")])
        XCTAssertEqual(holderAdmitted, .signed)
        let waiting = try await createProposal(
            try roleRequest(subject: researcher, role: TestRole.supervisor), in: stage.group, as: stage.founder)
        return Run(
            stage: stage,
            cell: cell,
            requesters: [
                "moderator": moderator,
                "narrowModerator": narrow,
                "founder": stage.founder,
                "cellOwner": stage.cellOwner,
                "nodeOwner": stage.nodeOwner,
                "stranger": await identity("stranger", displayName: "En fremmed"),
                "student": student,
                "researcher": researcher,
            ],
            subjects: [:],
            ownerProposalID: waiting.proposalID,
            roleCredentialID: roleCredentialID)
    }

    private func schema(_ field: String, for fixture: Fixture, in manifest: ExploreManifest) -> ValueType? {
        let operation = manifest.operations.first { $0.key == fixture.key && $0.method == fixture.method }
        guard case .object(let contract)? = operation?.contract else { return nil }
        return contract[field]
    }

    // MARK: Positive fixtures

    func testPositiveFixturesAreAccepted() async throws {
        let all = try fixtures("positive")
        XCTAssertFalse(all.isEmpty)
        let listed = try contractOperations()
        var run = try await makeRun()
        let manifest = try await run.cell.exploreManifest(requester: run.stage.cellOwner)
        var problems: [String] = []
        for fixture in all {
            XCTAssertEqual(fixture.given, "ready", "\(fixture.file): positive fixtures run in a ready group")
            XCTAssertEqual(fixture.expect, "accepted", "\(fixture.file) is not a positive fixture")
            XCTAssertNil(fixture.reasonCode, "\(fixture.file): an accepted call has no reason code")
            XCTAssertTrue(listed.contains(fixture.operation), "\(fixture.file): \(fixture.operation) is not in the contract file")
            if fixture.method == "set" {
                let payload = try await resolved(fixture.payload, fixture, run)
                let report = ExploreContractValidator.validate(
                    value: payload, against: schema(ExploreContract.Field.input, for: fixture, in: manifest))
                if report.ok == false {
                    problems.append("\(fixture.file): the payload is not what the contract takes: \(report.issues)")
                }
            }
            switch try await call(fixture, &run) {
            case .refused(let code):
                problems.append("\(fixture.file): refused with \(code)")
            case .accepted(let answer):
                let report = ExploreContractValidator.validate(
                    value: answer, against: schema(ExploreContract.Field.returns, for: fixture, in: manifest))
                if report.ok == false {
                    problems.append("\(fixture.file): the answer is not what the contract states: \(report.issues)")
                }
            }
        }
        XCTAssertTrue(problems.isEmpty, problems.joined(separator: "\n"))
        XCTAssertEqual(listed.subtracting(Set(all.map(\.operation))).sorted(), [], "operations without a positive fixture")

        // The calls did what they say, in the group's one log and vault: a
        // member admitted and signed, a revocation rejected.
        let log = try await storedLog(of: run.stage.group)
        let membership = log.records.filter { OrganizationActionClass.membershipActions.contains($0.proposal.actionClass) }
        XCTAssertEqual(membership.map(\.status), [.signed, .rejected])
        XCTAssertTrue(log.isIntact())
        let members = try await signedCredentials(run.stage).values.filter {
            $0.credentialSubject[OrganizationRoleCredential.Field.role] == .string(TestRole.member.rawValue)
        }
        XCTAssertEqual(members.count, 1)
    }

    // MARK: Negative fixtures

    func testNegativeFixturesAreRefusedWithTheStatedReasonCode() async throws {
        let all = try fixtures("negative")
        let listed = try contractOperations()
        var run = try await makeRun()
        let journalBefore = try await vaultJournalCount(run.stage)
        let recordsBefore = try await storedLog(of: run.stage.group).records.count
        var problems: [String] = []
        for kind in Self.requiredNegativeKinds {
            XCTAssertTrue(
                all.contains { $0.file.hasPrefix("negative/\(GroupMembershipContract.label).\(kind).") },
                "no negative fixture for \(GroupMembershipContract.label): \(kind)")
        }
        for given in Self.phases {
            if given == "stopped" {
                try await requestStop(on: run.stage.vault, as: run.stage.nodeOwner, reason: "Kontraktprøve: gruppa stoppes.")
            }
            for fixture in all where fixture.given == given {
                XCTAssertEqual(fixture.expect, "refused", "\(fixture.file) is not a negative fixture")
                let stated = try XCTUnwrap(fixture.reasonCode, "\(fixture.file) states no reason code")
                let unknownKey = fixture.file.contains(".unknown-key.")
                XCTAssertEqual(
                    listed.contains(fixture.operation), unknownKey == false,
                    "\(fixture.file): \(fixture.operation) is \(unknownKey ? "" : "not ")in the contract file")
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
        let journalAfter = try await vaultJournalCount(run.stage)
        XCTAssertEqual(journalAfter, journalBefore)
        let recordsAfter = try await storedLog(of: run.stage.group).records.count
        XCTAssertEqual(recordsAfter, recordsBefore)
    }
}
