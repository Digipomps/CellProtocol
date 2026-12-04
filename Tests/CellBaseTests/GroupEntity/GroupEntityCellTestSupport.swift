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

// What the group cell's suites share: a node with its own owner, the two
// cells of the fixture group on it, bound by the host, and the owners' way
// in, which is an Agreement the group cell signs for them. A restart is a new
// resolver and a new host on the same stored bytes and the same node ledger;
// both cells are restored by the UUIDs the node recorded.

extension FixtureGroup {
    /// The sentences of the fixture group, as its definition file has them.
    static var messages: GroupMessageTable {
        let data = try! Data(contentsOf: fixtureURL("group-definition.informasjonssystemer.json"))
        let object = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
        let messages = try! JSONSerialization.data(withJSONObject: object["messages"] as! [String: String])
        return try! JSONDecoder().decode(GroupMessageTable.self, from: messages)
    }

    /// The language of the fixture group, as its definition file has it.
    static var locale: String {
        let data = try! Data(contentsOf: fixtureURL("group-definition.informasjonssystemer.json"))
        let object = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
        return object["locale"] as! String
    }
}

/// Stands in for a host's fresh-authentication verifier. No WebAuthn: it
/// accepts evidence whose challenge is the expected one and whose signature
/// is the stub's own marker for that approver, and it keeps what it was
/// asked.
final class StubFreshAuthVerifier: GroupApprovalFreshAuthVerifying, @unchecked Sendable {
    private let lock = NSLock()
    private var isAccepting = true
    private var asked: [(challenge: Data, approverUUID: String)] = []
    private var hook: (@Sendable () async -> Void)?

    /// Runs before each answer, inside the group cell's gate.
    var beforeAnswer: (@Sendable () async -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return hook
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            hook = newValue
        }
    }

    static func signature(approverUUID: String) -> Data {
        Data("stub-fresh-auth-assertion:\(approverUUID)".utf8)
    }

    static func clientData(challenge: Data) -> Data {
        let encoded = challenge.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return Data(#"{"challenge":"\#(encoded)","type":"webauthn.get"}"#.utf8)
    }

    /// False makes every assertion fail, as a wrong key would.
    var accepting: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return isAccepting
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            isAccepting = newValue
        }
    }

    var calls: [(challenge: Data, approverUUID: String)] {
        lock.lock()
        defer { lock.unlock() }
        return asked
    }

    private func note(_ challenge: Data, _ approverUUID: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        asked.append((challenge, approverUUID))
        return isAccepting
    }

    func verify(
        evidence: IdentityLinkFreshAuthEvidence,
        expectedChallenge: Data,
        approver: IdentityPublicKeyDescriptor,
        now: Date
    ) async -> Bool {
        await beforeAnswer?()
        return note(expectedChallenge, approver.uuid)
            && evidence.challenge == expectedChallenge
            && evidence.signature == Self.signature(approverUUID: approver.uuid)
    }
}

/// Stands in for a host's recipient directory: a fixed table from a
/// reference to a public descriptor.
struct StubRecipientResolver: GroupRecipientResolving {
    var table: [String: IdentityPublicKeyDescriptor]
    /// The references whose invitation the recipient has accepted (true) or
    /// not yet (false). Absent: the directory does not know.
    var accepted: [String: Bool] = [:]

    func resolve(
        reference: String,
        requester: Identity
    ) async -> (descriptor: IdentityPublicKeyDescriptor, label: String)? {
        table[reference].map { ($0, $0.displayName ?? reference) }
    }

    func invitationAccepted(reference: String, requester: Identity) async -> Bool? {
        accepted[reference]
    }
}

/// Keeps every notice a group hands its host's delivery.
final class RecordingCredentialDelivery: GroupCredentialDelivering, @unchecked Sendable {
    private let lock = NSLock()
    private var held: [GroupCredentialNotice] = []

    var notices: [GroupCredentialNotice] {
        lock.lock()
        defer { lock.unlock() }
        return held
    }

    func notify(_ notice: GroupCredentialNotice) async -> GroupCredentialDeliveryOutcome {
        lock.lock()
        held.append(notice)
        lock.unlock()
        return .notified
    }
}

class GroupEntityCellTestCase: GroupVaultCellTestCase {
    typealias GroupState = GroupEntityCell.StateField
    typealias Genesis = GroupEntityCell.GenesisField
    typealias Proposal = GroupEntityCell.ProposalField

    /// Applied to the next process.
    var freshAuthVerifier: (any GroupApprovalFreshAuthVerifying)?
    var recipientResolver: (any GroupRecipientResolving)?
    var delivery: (any GroupCredentialDelivering)?
    /// The UUID of the group cell, as the node would record it.
    var groupUUID: String?
    /// The group cell of the running process, which `freshAuth` asks for a
    /// nonce.
    var activeGroup: GroupEntityCell?

    override func setUp() async throws {
        try await super.setUp()
        freshAuthVerifier = nil
        recipientResolver = nil
        delivery = nil
        groupUUID = nil
        activeGroup = nil
    }

    override func tearDown() async throws {
        activeGroup = nil
        try await super.tearDown()
    }

    /// An identity whose label is `displayName`, as a person names
    /// themselves.
    func identity(_ context: String, displayName: String) async -> Identity {
        let made = try! await identity(context)
        made.displayName = displayName
        await vault.saveIdentity(made)
        return made
    }

    /// Founders are labelled with their bare names.
    override func makeParties(
        founderNames: [String] = ["kjetil"], anchor: GroupAnchor = FixtureGroup.anchor
    ) async throws -> Parties {
        let parties = try await super.makeParties(founderNames: founderNames, anchor: anchor)
        for (founder, name) in zip(parties.founders, founderNames) {
            founder.displayName = name
            await vault.saveIdentity(founder)
        }
        return parties
    }

    /// The stored group cell brought back under its name on a new process
    /// whose host holds no group for it.
    func restoreUnregisteredGroupCell(uuid: String, owner: Identity) async throws -> GroupEntityCell {
        try await boot()
        try await resolver.addCellResolve(
            name: FixtureGroup.cellName,
            cellScope: .scaffoldUnique,
            persistency: .persistant,
            identityDomain: "test:unregistered-group",
            owner: owner,
            ownerPolicy: .strict,
            type: GroupEntityCell.self
        )
        let result = await resolver.restorePersistedNamedScaffoldCell(
            uuid: uuid, named: FixtureGroup.cellName, as: GroupEntityCell.self, requester: owner,
            authorization: CellResolverRecoveryAuthorization())
        guard case .restored(let restored) = result, let cell = restored as? GroupEntityCell else {
            throw GroupEntityTestFailure(what: "the stored group cell was not restored")
        }
        return cell
    }

    override func makeAdapters(custody: any OrganizationKeyCustodyProviding) -> GroupHostAdapters {
        let base = super.makeAdapters(custody: custody)
        return GroupHostAdapters(
            freshAuth: freshAuthVerifier ?? RefusingFreshAuthVerifier(),
            recipients: recipientResolver ?? NoRecipientDirectory(),
            custody: custody,
            nodeAnchor: base.nodeAnchor,
            ledgerAnchoring: base.ledgerAnchoring,
            creation: base.creation,
            delivery: delivery ?? HolderFetchOnly()
        )
    }

    struct GroupStage {
        var parties: Parties
        var definition: GroupDefinition
        var vault: OrganizationVaultCell
        var group: GroupEntityCell
        var cellOwner: Identity
        var founders: [Identity]
        var founder: Identity
        /// The node owner: the operator of every group on the node, and no
        /// owner of any.
        var nodeOwner: Identity
        var verifier: StubFreshAuthVerifier?
    }

    /// The fixture group's definition, with the sentences of its file.
    func groupDefinition(_ parties: Parties, genesisOpenUntil: String? = FixtureGroup.genesisOpenUntil) throws -> GroupDefinition {
        var draft = try makeDraft(parties, genesisOpenUntil: genesisOpenUntil)
        draft.messages = FixtureGroup.messages
        draft.locale = FixtureGroup.locale
        return try GroupDefinition(validating: draft)
    }

    /// A node with its own owner and both cells of the group on it. With
    /// `create`, every founder is admitted and signs the seal through the
    /// group cell, so the group exists.
    func makeGroupStage(
        founderNames: [String] = ["kjetil"],
        create: Bool = true,
        verifier withVerifier: Bool = true,
        now: Date = FixtureGroup.duringGenesis,
        definition: ((Parties) throws -> GroupDefinition)? = nil
    ) async throws -> GroupStage {
        let parties = try await makeParties(founderNames: founderNames)
        let groupDefinition = try definition?(parties) ?? self.groupDefinition(parties)
        var verifier: StubFreshAuthVerifier?
        if withVerifier {
            let stub = StubFreshAuthVerifier()
            freshAuthVerifier = stub
            verifier = stub
        }
        let vaultCell = try await startFresh(groupDefinition, now: now)
        let registration = try await host.registerGroupCell(groupDefinition, plan: .create)
        XCTAssertNil(registration.refusal)
        let group = try XCTUnwrap(registration.cell)
        groupUUID = group.uuid
        activeGroup = group
        let founder = try XCTUnwrap(parties.founders.first)
        let stage = GroupStage(
            parties: parties,
            definition: groupDefinition,
            vault: vaultCell,
            group: group,
            cellOwner: parties.cellOwner,
            founders: parties.founders,
            founder: founder,
            nodeOwner: try XCTUnwrap(nodeOwner),
            verifier: verifier
        )
        if create {
            try await createGroupThroughTheGroupCell(stage)
        }
        return stage
    }

    /// Every founder gets the owners' contract and signs the seal.
    func createGroupThroughTheGroupCell(_ stage: GroupStage) async throws {
        let sealHash = try stage.definition.expectedSealHash().base64EncodedString()
        for founder in stage.founders {
            let admitted = await admit(founder, to: stage.group)
            XCTAssertEqual(admitted, .signed)
            _ = try await stage.group.set(
                keypath: GroupEntityContract.genesisCreate,
                value: .object([Genesis.sealHash: .string(sealHash)]),
                requester: founder
            )
        }
        let state = try await groupState(stage.group, as: stage.founder)
        XCTAssertEqual(state[GroupState.phase], .string("ready"))
        genesisRecorded = true
    }

    /// A new process on the same stored bytes and the same node ledger. Both
    /// cells are restored by the UUIDs the node recorded.
    func restartGroup(
        _ stage: GroupStage,
        now: Date = FixtureGroup.duringGenesis,
        expectRefusal: Bool = false
    ) async throws -> GroupStage {
        clock.now = now
        try await boot()
        let vaultRegistration = try await host.registerVault(
            stage.definition,
            plan: .restore(uuid: try XCTUnwrap(vaultUUID), genesisRecorded: genesisRecorded),
            stop: try ledgerStop(of: stage.definition.anchor))
        let groupRegistration = try await host.registerGroupCell(
            stage.definition, plan: .restore(uuid: try XCTUnwrap(groupUUID), genesisRecorded: genesisRecorded))
        if expectRefusal == false {
            XCTAssertNil(vaultRegistration.refusal)
            XCTAssertNil(groupRegistration.refusal)
        }
        var restarted = stage
        restarted.vault = try XCTUnwrap(vaultRegistration.cell)
        restarted.group = try XCTUnwrap(groupRegistration.cell)
        activeGroup = restarted.group
        return restarted
    }

    static var ownerGrants: [(keypath: String, permission: String)] {
        GroupEntityCell.implementedReadKeys.map { ($0, "r---") }
            + GroupEntityCell.implementedWriteKeys.map { ($0, "-w--") }
            + [(GroupEntityCell.feedKey, "r---")]
    }

    /// A request for a contract on the group cell with exactly `grants`.
    func ownerRequest(
        for cell: GroupEntityCell,
        grants: [(keypath: String, permission: String)] = GroupEntityCellTestCase.ownerGrants
    ) -> Agreement {
        let request = Agreement(owner: cell.storedOwnerIdentity)
        request.name = "Owner of the group"
        request.grants = grants.map { Grant(keypath: $0.keypath, permission: $0.permission) }
        request.conditions = [GroupEntityCell.admissionCondition]
        request.duration = 60 * 60
        return request
    }

    /// Asks the group cell for the owners' contract as `identity`.
    func admit(_ identity: Identity, to cell: GroupEntityCell) async -> AgreementState {
        await cell.addAgreement(ownerRequest(for: cell), for: identity)
    }

    /// The group cell's `state`, read as `requester`.
    func groupState(_ cell: GroupEntityCell, as requester: Identity) async throws -> Object {
        let value = try await cell.get(keypath: GroupEntityContract.state, requester: requester)
        guard case .object(let object) = value else {
            throw GroupEntityTestFailure(what: "state is not an object: \(value)")
        }
        return object
    }

    func rows(_ value: ValueType?, file: StaticString = #filePath, line: UInt = #line) -> [Object] {
        guard case .list(let list)? = value else {
            XCTFail("not a list: \(String(describing: value))", file: file, line: line)
            return []
        }
        return list.compactMap { row in
            if case .object(let object) = row { return object }
            return nil
        }
    }

    func assertGroupError(
        _ expected: GroupEntityCellError,
        _ what: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () async throws -> Any?
    ) async {
        do {
            let value = try await body()
            XCTFail("\(what) was accepted: \(String(describing: value))", file: file, line: line)
        } catch let error as GroupEntityCellError {
            XCTAssertEqual(error, expected, what, file: file, line: line)
        } catch {
            XCTFail("\(what) failed with \(error)", file: file, line: line)
        }
    }

    /// All a reader gets from a refused group on these suites' host.
    static let groupRefusedFields = GroupEntityCell.StateField.refusedFields.union([GroupState.testHost])

    func assertGroupRefused(
        _ state: Object,
        _ code: GroupEntityRefusal,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(state[GroupState.phase], .string("refused"), file: file, line: line)
        XCTAssertEqual(state[GroupState.refusal], .string(code.rawValue), file: file, line: line)
        XCTAssertEqual(Set(state.keys), Self.groupRefusedFields, file: file, line: line)
    }

    // MARK: Storage

    /// The group cell as storage holds it now: a detached instance decoded
    /// from the cell file, never started.
    func storedGroupCell(uuid: String) async throws -> GroupEntityCell {
        try resolver.registerPersistedCellType(GroupEntityCell.self)
        guard case .loaded(let cell) = await resolver.loadTypedEmitCellResultFromOwnStorage(with: uuid) else {
            throw GroupEntityTestFailure(what: "storage holds no readable cell \(uuid)")
        }
        return try XCTUnwrap(cell as? GroupEntityCell)
    }

    /// Does what someone with the disk can do: replaces one field of the
    /// stored group cell file. The running cell is not told.
    func rewriteStoredGroupField(of cell: GroupEntityCell, _ key: String, to value: Any?) async throws {
        let encoded = try JSONEncoder().encode(cell)
        var object = try XCTUnwrap(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        if let value {
            object[key] = value
        } else {
            object.removeValue(forKey: key)
        }
        let rewritten = try JSONDecoder().decode(
            GroupEntityCell.self,
            from: try JSONSerialization.data(withJSONObject: object)
        )
        XCTAssertEqual(rewritten.uuid, cell.uuid)
        try storage.storeCell(cellName: String(describing: GroupEntityCell.self), cell: rewritten, uuid: rewritten.uuid)
    }

    /// Replaces the log bytes in the stored cell file.
    func rewriteStoredLog(of cell: GroupEntityCell, to next: Data?) async throws {
        try await rewriteStoredGroupField(of: cell, "logData", to: next?.base64EncodedString())
        let stored = try await storedGroupCell(uuid: cell.uuid).persistedLogData
        XCTAssertEqual(stored, next)
    }

    /// The log storage holds for `cell` now.
    func storedLog(of cell: GroupEntityCell) async throws -> GroupProposalLog {
        let stored = try await storedGroupCell(uuid: cell.uuid)
        return try JSONDecoder().decode(GroupProposalLog.self, from: try XCTUnwrap(stored.persistedLogData))
    }

    // MARK: Proposals through the group cell

    /// A public descriptor as an object in the form the definition file
    /// takes, which is what a surface sends.
    func descriptorObject(_ descriptor: IdentityPublicKeyDescriptor) -> ValueType {
        var object: Object = [:]
        for (key, value) in descriptorJSON(descriptor) {
            object[key] = .string(String(describing: value))
        }
        return .object(object)
    }

    func roleRequest(
        subject: Identity,
        role: String = TestRole.student,
        cohort: String? = "2026",
        validUntil: String = "2027-06-30T00:00:00Z"
    ) throws -> Object {
        var payload: Object = [
            Proposal.kind: .string(OrganizationActionClass.roleIssue),
            Proposal.subject: descriptorObject(try descriptor(subject)),
            Proposal.role: .string(role),
            Proposal.validUntil: .string(validUntil),
        ]
        if let cohort {
            payload[Proposal.cohort] = .string(cohort)
        }
        return payload
    }

    func revokeRequest(_ credentialIDs: [String]) -> Object {
        [
            Proposal.kind: .string(OrganizationActionClass.roleRevoke),
            Proposal.credentialIDs: .list(credentialIDs.map(ValueType.string)),
        ]
    }

    func amendRequest(
        templateID: String? = nil,
        addOwner: IdentityPublicKeyDescriptor? = nil,
        removeOwnerUUID: String? = nil
    ) -> Object {
        var payload: Object = [Proposal.kind: .string(OrganizationActionClass.policyAmend)]
        if let templateID {
            payload[Proposal.templateID] = .string(templateID)
        }
        if let addOwner {
            payload[Proposal.addOwner] = descriptorObject(addOwner)
        }
        if let removeOwnerUUID {
            payload[Proposal.removeOwnerUUID] = .string(removeOwnerUUID)
        }
        return payload
    }

    /// A shown summary without the reference (" Ref. <fingerprint>.") a
    /// proposal row adds; what the journal says.
    static func withoutReference(_ shown: String) -> String {
        guard let range = shown.range(of: " Ref. ", options: .backwards) else { return shown }
        return String(shown[..<range.lowerBound])
    }

    struct CreatedProposal {
        var proposalID: String
        var proposalHash: Data
        var proposal: OrganizationActionProposal
        var summary: String
        var rule: ValueType?
        var expiresAt: String
    }

    func created(from result: ValueType?, _ what: String) throws -> CreatedProposal {
        guard case .object(let object)? = result,
              case .string(let proposalID)? = object[Proposal.proposalID],
              case .string(let hashText)? = object[Proposal.proposalHash],
              let proposalHash = Data(base64Encoded: hashText),
              case .data(let proposalJSON)? = object[Proposal.proposalJSON],
              case .string(let summary)? = object[Proposal.summary],
              case .string(let expiresAt)? = object[Proposal.expiresAt] else {
            throw GroupEntityTestFailure(what: "\(what) did not return a proposal: \(String(describing: result))")
        }
        let proposal = try JSONDecoder().decode(OrganizationActionProposal.self, from: proposalJSON)
        XCTAssertEqual(proposal.proposalID, proposalID)
        XCTAssertEqual(try proposal.proposalHash(), proposalHash)
        return CreatedProposal(
            proposalID: proposalID,
            proposalHash: proposalHash,
            proposal: proposal,
            summary: summary,
            rule: object[Proposal.rule],
            expiresAt: expiresAt
        )
    }

    /// Calls `proposal.create` as `requester` and decodes the answer.
    func createProposal(_ payload: Object, in group: GroupEntityCell, as requester: Identity) async throws -> CreatedProposal {
        let result = try await group.set(
            keypath: GroupEntityContract.proposalCreate,
            value: .object(payload),
            requester: requester
        )
        return try created(from: result, "proposal.create")
    }

    /// What `proposal.challenge` answered.
    struct IssuedChallenge {
        var nonce: Data
        var challenge: Data
        var expiresAt: String
        var approver: IdentityPublicKeyDescriptor
    }

    /// Asks `group` for the nonce `approver`'s answer must carry.
    func challenge(
        _ proposalID: String,
        _ decision: OrganizationApprovalDecision,
        as approver: Identity,
        in group: GroupEntityCell? = nil
    ) async throws -> IssuedChallenge {
        let cell = try XCTUnwrap(group ?? activeGroup)
        let result = try await cell.set(
            keypath: GroupEntityContract.proposalChallenge,
            value: .object([Proposal.proposalID: .string(proposalID), Proposal.decision: .string(decision.rawValue)]),
            requester: approver
        )
        guard case .object(let object)? = result,
              case .data(let nonce)? = object[Proposal.nonce],
              case .data(let challenge)? = object[Proposal.challenge],
              case .string(let expiresAt)? = object[Proposal.expiresAt],
              case .data(let approverJSON)? = object[Proposal.approverJSON] else {
            throw GroupEntityTestFailure(what: "proposal.challenge did not answer a nonce: \(String(describing: result))")
        }
        return IssuedChallenge(
            nonce: nonce, challenge: challenge, expiresAt: expiresAt,
            approver: try JSONDecoder().decode(IdentityPublicKeyDescriptor.self, from: approverJSON))
    }

    /// Evidence over `challenge`: client data that carries it and a
    /// signature only the stub verifier accepts.
    func evidence(challenge: Data, approver: Identity, performedAt: Date? = nil) -> IdentityLinkFreshAuthEvidence {
        IdentityLinkFreshAuthEvidence(
            method: "passkey",
            challenge: challenge,
            performedAt: IdentityLinkProtocolService.iso8601(performedAt ?? clock.now),
            clientDataJSON: StubFreshAuthVerifier.clientData(challenge: challenge),
            signature: StubFreshAuthVerifier.signature(approverUUID: approver.uuid)
        )
    }

    /// What a fresh authentication for this proposal, decision and approver
    /// looks like to the cell: it first asks the group cell for a nonce,
    /// then answers the challenge that nonce gives.
    func freshAuth(
        _ proposal: OrganizationActionProposal,
        _ decision: OrganizationApprovalDecision,
        approver: Identity,
        performedAt: Date? = nil,
        in group: GroupEntityCell? = nil
    ) async throws -> IdentityLinkFreshAuthEvidence {
        let issued = try await challenge(proposal.proposalID, decision, as: approver, in: group)
        return evidence(challenge: issued.challenge, approver: approver, performedAt: performedAt)
    }

    /// The approver's own signed decision with `evidence`, as the JSON bytes
    /// `proposal.approve` and `proposal.reject` take.
    func approvalJSON(
        _ proposal: OrganizationActionProposal,
        by approver: Identity,
        _ decision: OrganizationApprovalDecision = .approve,
        evidence: IdentityLinkFreshAuthEvidence?,
        role: OrganizationRole = TestRole.owner
    ) async throws -> Data {
        try JSONEncoder().encode(try await OrganizationApproval.signed(
            proposal: proposal,
            approver: approver,
            role: role,
            decision: decision,
            freshAuthEvidence: evidence,
            now: clock.now
        ))
    }

    func decidePayload(_ proposalID: String, _ approvalJSON: Data) -> ValueType {
        .object([Proposal.proposalID: .string(proposalID), Proposal.approvalJSON: .data(approvalJSON)])
    }

    /// The approver decides with fresh authentication over a nonce the group
    /// cell issued, through the key that stands for the decision.
    @discardableResult
    func decide(
        _ created: CreatedProposal,
        in group: GroupEntityCell,
        as approver: Identity,
        _ decision: OrganizationApprovalDecision = .approve
    ) async throws -> Object {
        // The approver signs as the owner role of the group's own policy:
        // a group declared at runtime has an owner role nobody chose.
        let ownerRole = await group.binding().bound.map { OrganizationRole(rawValue: $0.definition.ownerRoleID) }
        let approval = try await approvalJSON(
            created.proposal, by: approver, decision,
            evidence: try await freshAuth(created.proposal, decision, approver: approver, in: group),
            role: ownerRole ?? TestRole.owner
        )
        let result = try await group.set(
            keypath: decision == .approve ? GroupEntityContract.proposalApprove : GroupEntityContract.proposalReject,
            value: decidePayload(created.proposalID, approval),
            requester: approver
        )
        guard case .object(let object)? = result else {
            throw GroupEntityTestFailure(what: "the decision was not answered: \(String(describing: result))")
        }
        return object
    }

    /// The group cell's `log`, read as `requester`.
    func groupLog(_ cell: GroupEntityCell, as requester: Identity) async throws -> Object {
        let value = try await cell.get(keypath: GroupEntityContract.log, requester: requester)
        guard case .object(let object) = value else {
            throw GroupEntityTestFailure(what: "log is not an object: \(value)")
        }
        return object
    }

    func vaultJournalCount(_ stage: GroupStage) async throws -> ValueType? {
        try await vaultState(stage.vault, as: stage.cellOwner)[OrganizationVaultCell.StateField.journalCount]
    }

    /// Waits until the collector holds an event with `topic`.
    func awaitEvent(_ topic: String, in events: GroupTestFlowCollector) async throws -> FlowElement {
        try await withTimeout(seconds: 20, "no \(topic) event reached the feed") {
            while events.elements.contains(where: { $0.topic == topic }) == false {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
        }
        return try XCTUnwrap(events.elements.first { $0.topic == topic })
    }

    /// Proposes a role for `subject` as `proposer` and has `approvers`
    /// approve it. Returns the id of the credential the vault signed.
    @discardableResult
    func issueRoleThroughTheGroup(
        _ stage: GroupStage,
        to subject: Identity,
        role: String = TestRole.student,
        validUntil: String = "2027-06-30T00:00:00Z",
        approvers: [Identity]? = nil
    ) async throws -> String {
        let deciders = approvers ?? [stage.founder]
        let created = try await createProposal(
            try roleRequest(subject: subject, role: role, validUntil: validUntil),
            in: stage.group, as: try XCTUnwrap(deciders.first))
        var last: Object = [:]
        for approver in deciders {
            last = try await decide(created, in: stage.group, as: approver)
        }
        guard last[Proposal.status] == .string("signed"), case .string(let id)? = last[Proposal.resultRef] else {
            throw GroupEntityTestFailure(what: "the role was not signed: \(last)")
        }
        return id
    }
}
