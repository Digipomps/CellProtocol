// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
@_spi(Testing) @_spi(CellRuntimeRecovery) @testable import CellBase
import CellBaseTestSupport

/// What the suites of `GroupEntityHost.start` share: a node anchor directory
/// that outlives a restart, processes that start from definitions alone, and
/// the groups' cells as the host's resolver holds them.
///
/// Each test binds the process's status registry to its own node anchor, so
/// the binding and the registry's saver are taken away before and after it.
class GroupHostStartTestCase: GroupEntityCellTestCase {
    var anchorDirectory: URL!
    var ledgerAnchoring: GroupLedgerAnchoring = .sameNode(acknowledging: .pinOnSameDisk)
    var lastReport: GroupRegistrationReport?
    /// The creation policy of the next process.
    var creation: GroupCreationPolicy = .closed

    override func setUp() async throws {
        try await super.setUp()
        await GroupStatusHighWaterMarks.resetBindingsForTesting(CredentialStatusRegistry.shared)
        // The rig's node anchor directory, kept across every restart.
        anchorDirectory = node.anchorDirectory
        try FileManager.default.createDirectory(at: anchorDirectory, withIntermediateDirectories: true)
        ledgerAnchoring = .sameNode(acknowledging: .pinOnSameDisk)
        lastReport = nil
        creation = .closed
    }

    override func tearDown() async throws {
        await GroupStatusHighWaterMarks.resetBindingsForTesting(CredentialStatusRegistry.shared)
        if let anchorDirectory {
            try? FileManager.default.removeItem(at: anchorDirectory)
        }
        lastReport = nil
        try await super.tearDown()
    }

    override func makeAdapters(custody: any OrganizationKeyCustodyProviding) -> GroupHostAdapters {
        let base = super.makeAdapters(custody: custody)
        guard anchorDirectory == node.anchorDirectory else {
            // A test that moved the node to another anchor directory.
            return GroupHostAdapters(
                freshAuth: base.freshAuth,
                recipients: base.recipients,
                custody: custody,
                nodeAnchor: FileGroupNodeAnchorStore(directory: anchorDirectory),
                ledgerAnchoring: ledgerAnchoring,
                creation: creation,
                delivery: base.delivery
            )
        }
        return node.adapters(
            custody: custody,
            freshAuth: base.freshAuth,
            recipients: base.recipients,
            ledgerAnchoring: ledgerAnchoring,
            creation: creation,
            delivery: base.delivery
        )
    }

    var anchorStore: FileGroupNodeAnchorStore {
        FileGroupNodeAnchorStore(directory: anchorDirectory)
    }

    // MARK: Processes

    /// A new process on the test's storage and node anchor: a new resolver,
    /// a test host on it, and `start` with `definitions`.
    @discardableResult
    func startNode(
        _ definitions: [GroupDefinition],
        options: GroupStartOptions = GroupStartOptions(),
        now: Date? = nil
    ) async throws -> GroupRegistrationReport {
        if let now { clock.now = now }
        await CredentialStatusRegistry.shared.clear()
        try await boot(withLedger: false)
        let report = try await host.start(declared: definitions, options: options)
        lastReport = report
        return report
    }

    /// `startNode`, for a start that must throw. Returns the error.
    func startNodeFailing(
        _ definitions: [GroupDefinition],
        options: GroupStartOptions = GroupStartOptions(),
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> GroupStartError? {
        do {
            try await startNode(definitions, options: options)
            XCTFail("the start went through", file: file, line: line)
            return nil
        } catch let error as GroupStartError {
            return error
        }
    }

    func liveVault(_ definition: GroupDefinition, on resolver: CellResolver? = nil) async -> OrganizationVaultCell? {
        await (resolver ?? self.resolver).liveNamedCell(named: definition.names.vault) as? OrganizationVaultCell
    }

    func liveGroup(_ definition: GroupDefinition, on resolver: CellResolver? = nil) async -> GroupEntityCell? {
        await (resolver ?? self.resolver).liveNamedCell(named: definition.names.group) as? GroupEntityCell
    }

    /// Names that have a resolve on the current resolver, among `names`.
    func resolvedNames(_ names: [String]) async -> [String] {
        var held: [String] = []
        for name in names where await resolver.resolveOwnerPolicy(named: name) != nil {
            held.append(name)
        }
        return held
    }

    /// The node ledger as the current host holds it.
    func currentLedger() throws -> GroupLedger {
        try XCTUnwrap(host.openedLedger?.cell.ledger, "the host has no ledger open")
    }

    func ledgerView() throws -> GroupLedgerView {
        guard case .verified(let view) = try currentLedger().read(nodeKey: try descriptor(nodeOwner)) else {
            throw GroupEntityTestFailure(what: "the node ledger does not verify")
        }
        return view
    }

    var directoryCellUUID: String? {
        host.openedLedger?.cell.uuid
    }

    /// The node ledger as the stored directory cell holds it, read through
    /// a resolver of its own that nothing else uses.
    func storedLedger(directoryUUID: String) async throws -> GroupLedger? {
        let reader = CellResolver.makeIsolatedForTesting()
        reader.tcUtility = TypedCellUtility(storage: storage)
        try reader.registerPersistedCellType(GroupDirectoryCell.self)
        guard case .loaded(let found) = await reader.loadTypedEmitCellResultFromOwnStorage(with: directoryUUID),
              let cell = found as? GroupDirectoryCell else {
            throw GroupEntityTestFailure(what: "storage holds no directory cell under \(directoryUUID)")
        }
        return cell.ledger
    }

    // MARK: Stages

    /// A fresh node started with the fixture group, and, with `create`, the
    /// group founded through its group cell.
    func startStage(
        founderNames: [String] = ["kjetil"],
        create: Bool = true,
        now: Date = FixtureGroup.duringGenesis
    ) async throws -> GroupStage {
        let parties = try await makeParties(founderNames: founderNames)
        let definition = try groupDefinition(parties)
        let stub = StubFreshAuthVerifier()
        freshAuthVerifier = stub
        let report = try await startNode([definition], now: now)
        XCTAssertEqual(report.status(of: definition.anchor), .awaitingGenesis)
        let stage = try await stageOnCurrentNode(parties: parties, definition: definition, verifier: stub)
        if create {
            try await createGroupThroughTheGroupCell(stage)
        }
        return stage
    }

    /// The stage of `definition` as the current host runs it.
    func stageOnCurrentNode(
        parties: Parties, definition: GroupDefinition, verifier: StubFreshAuthVerifier?
    ) async throws -> GroupStage {
        let foundVault = await liveVault(definition)
        let foundGroup = await liveGroup(definition)
        let vaultCell = try XCTUnwrap(foundVault, "no vault cell under its name")
        let group = try XCTUnwrap(foundGroup, "no group cell under its name")
        vaultUUID = vaultCell.uuid
        groupUUID = group.uuid
        activeGroup = group
        return GroupStage(
            parties: parties,
            definition: definition,
            vault: vaultCell,
            group: group,
            cellOwner: parties.cellOwner,
            founders: parties.founders,
            founder: try XCTUnwrap(parties.founders.first),
            nodeOwner: try XCTUnwrap(nodeOwner),
            verifier: verifier
        )
    }

    /// A new process started with `definitions` (the stage's by default),
    /// and the stage's group as that process runs it.
    func restartStage(
        _ stage: GroupStage,
        definitions: [GroupDefinition]? = nil,
        options: GroupStartOptions = GroupStartOptions(),
        now: Date = FixtureGroup.duringGenesis
    ) async throws -> (stage: GroupStage, report: GroupRegistrationReport) {
        let report = try await startNode(definitions ?? [stage.definition], options: options, now: now)
        let restarted = try await stageOnCurrentNode(
            parties: stage.parties, definition: stage.definition, verifier: stage.verifier)
        return (restarted, report)
    }

    /// A second group with keys of its own, a founder of its own, and a
    /// genesis window open as long as the fixture group's.
    func secondGroup(
        slug: String = "second-group", displayName: String = "Second group"
    ) async throws -> (parties: Parties, definition: GroupDefinition) {
        let anchor = try GroupAnchor(slug: slug)
        let parties = try await makeParties(founderNames: ["founder-of-\(slug)"], anchor: anchor)
        let definition = try GroupDefinition(validating: GroupDefinition.Draft(
            anchor: anchor,
            displayName: displayName,
            credentialType: "SecondRoleCredential",
            ownershipTemplateID: OwnershipAgreement.oneAlone.templateID,
            ownerRoleID: TestRole.owner.rawValue,
            sealedAt: FixtureGroup.sealedAt,
            timeZoneID: "UTC",
            initialRoles: .open,
            purposePrefix: "purpose://test.\(slug).",
            founders: try parties.founders.map(descriptor),
            custodianKey: try descriptor(parties.custodian),
            cellOwnerKey: try descriptor(parties.cellOwner),
            keyCustody: .softwareTestKeyAllowed,
            trust: .pinned(genesisOpenUntil: FixtureGroup.genesisOpenUntil)
        ))
        return (parties, definition)
    }

    /// Puts another identity under `context` in the node's identity vault,
    /// as an operator who provisioned the wrong key would.
    @discardableResult
    func replaceIdentity(at context: String) async throws -> Identity {
        var fresh = try await identity("replacement:\(context):\(UUID().uuidString)")
        await vault.addIdentity(identity: &fresh, for: context)
        let held = await vault.identity(for: context, makeNewIfNotFound: false)
        XCTAssertEqual(held?.uuid, fresh.uuid, "the vault did not take the replacement")
        return fresh
    }

    // MARK: Assertions

    /// The vault's and the group cell's answers for a group the host holds
    /// refused with `code`: both cells refuse, a founder reads the code and
    /// nothing else, and no set goes through.
    func assertGroupRefusedEverywhere(
        _ definition: GroupDefinition,
        _ code: GroupEntityRefusal,
        founder: Identity,
        cellOwner: Identity,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let status = await host.status(of: definition.anchor)
        XCTAssertEqual(status, .refused(code), file: file, line: line)
        if let group = await liveGroup(definition) {
            let admitted = await admit(founder, to: group)
            XCTAssertEqual(admitted, .signed, file: file, line: line)
            let state = try await groupState(group, as: founder)
            // A founder reads why, and nothing from storage.
            XCTAssertEqual(Set(state.keys), Self.groupRefusedFields, "a refused group cell shows more", file: file, line: line)
            XCTAssertEqual(state[GroupState.phase], .string("refused"), file: file, line: line)
            XCTAssertEqual(state[GroupState.refusal], .string(code.rawValue), file: file, line: line)
            let student = try await identity("student:\(UUID().uuidString)")
            let roleValue = ValueType.object(try roleRequest(subject: student))
            await assertGroupError(.notReady(code), "proposal.create on a refused group", file: file, line: line) {
                try await group.set(keypath: GroupEntityContract.proposalCreate, value: roleValue, requester: founder)
            }
            let sealHash = try definition.expectedSealHash().base64EncodedString()
            await assertGroupError(.notReady(code), "genesis.create on a refused group", file: file, line: line) {
                try await group.set(
                    keypath: GroupEntityContract.genesisCreate,
                    value: .object([Genesis.sealHash: .string(sealHash)]),
                    requester: founder)
            }
        }
        if let vault = await liveVault(definition) {
            let state = try await vaultState(vault, as: cellOwner)
            XCTAssertEqual(Set(state.keys), Self.refusedFields, "a refused vault cell shows more", file: file, line: line)
            XCTAssertEqual(state[Field.phase], .string("refused"), file: file, line: line)
            XCTAssertEqual(state[Field.refusal], .string(code.rawValue), file: file, line: line)
        }
    }

    /// The fixture group's credential as its holder reads it.
    func credential(_ credentialID: String, of stage: GroupStage, heldBy holder: Identity) async throws -> VCClaim {
        let value = try await stage.group.get(keypath: GroupEntityContract.credentialsMine, requester: holder)
        guard case .object(let object) = value else {
            throw GroupEntityTestFailure(what: "credentials.mine answered \(value)")
        }
        let row = try XCTUnwrap(rows(object[GroupEntityCell.CredentialField.credentials]).first {
            $0[GroupEntityCell.CredentialField.id] == .string(credentialID)
        })
        guard case .data(let json)? = row[GroupEntityCell.CredentialField.credentialJSON] else {
            throw GroupEntityTestFailure(what: "no credential bytes")
        }
        return try JSONDecoder().decode(VCClaim.self, from: json)
    }

    /// The issuer DID the vault of `stage` signs under.
    func issuerDID(of stage: GroupStage) async throws -> String {
        let state = try await vaultState(stage.vault, as: stage.cellOwner)
        guard case .string(let did)? = state[Field.issuerDID] else {
            throw GroupEntityTestFailure(what: "the vault names no issuer")
        }
        return did
    }
}
