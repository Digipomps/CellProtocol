// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
@_spi(HAVENRuntime) @testable import CellBase

/// An owner-signed Contract (and its revocation) must be consumed by a remote
/// cell over the bridge exactly as by the same cell in process. Every scenario
/// runs twice through `any Emit`: once on the cell itself, once on a client
/// bridge connected to that cell.
final class BridgedExternalContractTests: XCTestCase {
    private final class PairedTransport: BridgeTransportProtocol {
        weak var peer: BridgeDelegateProtocol?
        private let lock = NSLock()
        private var commands: [BridgeCommand] = []
        static func new() -> BridgeTransportProtocol { PairedTransport() }
        func setDelegate(_ delegate: BridgeDelegateProtocol) {}
        func setup(_ endpointURL: URL, identity: Identity) async throws {}
        func identityVault(for identity: Identity?) async -> IdentityVaultProtocol { CellBase.defaultIdentityVault! }
        func snapshot() -> [BridgeCommand] { lock.withLock { commands } }
        func sendData(_ data: Data) async throws {
            let command = try JSONDecoder().decode(BridgeCommand.self, from: data)
            lock.withLock { commands.append(command) }
            // Deliberately hydrate with the host vault: the subject key is not in it.
            command.identity?.identityVault = CellBase.defaultIdentityVault
            if command.command == .response {
                try await peer?.consumeResponse(command: command)
            } else {
                try await peer?.consumeCommand(command: command)
            }
        }
    }

    /// No admission through set keypaths: only the Emit entry points.
    private final class ProbeCell: GeneralCell {
        required init(owner: Identity) async {
            await super.init(owner: owner)
            name = "probe-name"
        }
        required init(from decoder: Decoder) throws { try super.init(from: decoder) }
        override func installCellRuntimeBindingsForAccess() async throws {
            await addInterceptForGet(requester: storedOwnerIdentity, key: "name") { _, _ in .string(self.name) }
        }
    }

    private struct Fixture {
        let owner: Identity
        let subject: Identity
        let cell: ProbeCell
        let emit: any Emit
        let meddle: any Meddle
        let transport: PairedTransport?
        /// Transports hold their peers weakly; the fixture keeps both ends alive.
        var bridges: [BridgeBase] = []
    }

    private var previousVault: IdentityVaultProtocol?
    private var previousResolver: CellResolverProtocol?
    private var previousDebug = false

    override func setUp() {
        super.setUp()
        previousVault = CellBase.defaultIdentityVault
        previousResolver = CellBase.defaultCellResolver
        previousDebug = CellBase.debugValidateAccessForEverything
        CellBase.debugValidateAccessForEverything = false
    }

    override func tearDown() {
        CellBase.defaultIdentityVault = previousVault
        CellBase.defaultCellResolver = previousResolver
        CellBase.debugValidateAccessForEverything = previousDebug
        super.tearDown()
    }

    private func identity(_ vault: EphemeralIdentityVault, _ label: String) async -> Identity {
        var identity = Identity(UUID().uuidString, displayName: label, identityVault: vault)
        await vault.addIdentity(identity: &identity, for: label)
        return identity
    }

    /// Owner key, subject key and host key live in three separate vaults.
    private func fixture(bridged: Bool) async throws -> Fixture {
        let ownerVault = EphemeralIdentityVault(), subjectVault = EphemeralIdentityVault(), hostVault = EphemeralIdentityVault()
        let owner = await identity(ownerVault, "contract-owner")
        let subject = await identity(subjectVault, "contract-subject")
        CellBase.defaultIdentityVault = hostVault
        let house = await identity(hostVault, "bridge-host")
        let cell = await ProbeCell(owner: owner.publicIdentitySnapshot())
        cell.agreementTemplate.conditions = []
        cell.agreementTemplate.grants = [Grant(keypath: "name", permission: "r---")]
        cell.agreementTemplate.duration = 3600
        guard bridged else { return Fixture(owner: owner, subject: subject, cell: cell, emit: cell, meddle: cell, transport: nil) }

        let name = "ContractProbe-\(UUID().uuidString)"
        let resolver = MockCellResolver()
        CellBase.defaultCellResolver = resolver
        try await resolver.registerNamedEmitCell(name: name, emitCell: cell, scope: .template, identity: house)
        let outgoing = PairedTransport(), incoming = PairedTransport()
        let client = try await BridgeBase(BridgeBase.Config(owner: subject, transport: outgoing, connection: .outbound,
            identityProofScopes: [.init(domain: cell.identityDomain, resource: cell.uuid)]))
        let server = try await BridgeBase(BridgeBase.Config(owner: house, transport: incoming,
            connection: .inbound(publisherUuid: name), inboundPublisherLookupIdentity: house))
        try await client.setTransport(outgoing, connection: .outbound)
        try await server.setTransport(incoming, connection: .inbound(publisherUuid: name))
        outgoing.peer = server
        incoming.peer = client
        for endpoint in [client, server] {
            try await authenticateBridgeFixture(endpoint, principal: subject)
        }
        return Fixture(owner: owner, subject: subject, cell: cell, emit: client, meddle: client,
                       transport: incoming, bridges: [client, server])
    }

    private func signedContract(_ f: Fixture, subject: Identity? = nil) async throws -> Contract {
        let subject = subject ?? f.subject
        let agreement = Agreement(owner: f.owner.publicIdentitySnapshot())
        agreement.state = .signed
        agreement.signatories = [f.owner.publicIdentitySnapshot(), subject.publicIdentitySnapshot()]
        agreement.conditions = []
        agreement.grants = [Grant(keypath: "name", permission: "r---")]
        agreement.duration = 600
        let contract = try await Contract.signed(agreement: agreement, issuer: f.owner,
            subject: subject.publicIdentitySnapshot(), domain: f.cell.identityDomain,
            issuedAt: Date(), targetCellUUID: f.cell.uuid)
        return try JSONDecoder().decode(Contract.self, from: JSONEncoder().encode(contract))
    }

    private func canRead(_ f: Fixture) async -> Bool {
        // A bridged denial may arrive as an error value rather than a throw.
        guard let value = try? await f.meddle.get(keypath: "name", requester: f.subject) else { return false }
        return value == .string("probe-name")
    }

    private struct Snapshot: Decodable { let contracts: [Contract] }
    private func installedContracts(_ cell: GeneralCell) async -> Int {
        guard let data = try? JSONEncoder().encode(cell),
              let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data) else { return -1 }
        return snapshot.contracts.count
    }

    // Goal: an owner-signed contract presented over the bridge admits its
    // proven subject, and the owner's revocation over the bridge removes it,
    // with the same results as the local call.
    func testOwnerSignedContractAndRevocationBehaveTheSameLocallyAndOverBridge() async throws {
        for bridged in [false, true] {
            let f = try await fixture(bridged: bridged)
            let readBefore = await canRead(f)
            XCTAssertFalse(readBefore, "bridged=\(bridged): no access before the contract")

            let contract = try await signedContract(f)
            let state = try await f.emit.acceptExternallySignedAgreement(contract, for: f.subject)
            XCTAssertEqual(state, .signed, "bridged=\(bridged)")
            let installed = await installedContracts(f.cell)
            XCTAssertEqual(installed, 1, "bridged=\(bridged)")
            let readAfter = await canRead(f)
            XCTAssertTrue(readAfter, "bridged=\(bridged): the contract must grant its read")

            let revocation = try await ContractRevocation.signed(contract: contract, owner: f.owner)
            let revoked = try await f.emit.acceptExternallySignedRevocation(revocation, requester: f.subject)
            XCTAssertTrue(revoked, "bridged=\(bridged)")
            let replay = try await f.emit.acceptExternallySignedRevocation(revocation, requester: f.subject)
            XCTAssertFalse(replay, "bridged=\(bridged): a revocation applies once")
            let readRevoked = await canRead(f)
            XCTAssertFalse(readRevoked, "bridged=\(bridged): revoked access must end")
        }
    }

    // Goal: the bridge adds no shortcut. The presenter must still prove the
    // signed subject's private key; over the bridge that proof travels back
    // to the client, which signs only with its own key.
    func testContractForAnotherSubjectIsRejectedLocallyAndOverBridge() async throws {
        for bridged in [false, true] {
            let f = try await fixture(bridged: bridged)
            let otherVault = EphemeralIdentityVault()
            let other = await identity(otherVault, "someone-else")
            let contract = try await signedContract(f, subject: other)
            let state = try await f.emit.acceptExternallySignedAgreement(contract, for: f.subject)
            XCTAssertEqual(state, .rejected, "bridged=\(bridged)")
            let installed = await installedContracts(f.cell)
            XCTAssertEqual(installed, 0, "bridged=\(bridged)")
            let read = await canRead(f)
            XCTAssertFalse(read, "bridged=\(bridged)")
        }
    }

    // Goal: the subject's key proof for a bridged contract is answered by the
    // client's own vault through the bridge signing channel, not by the host.
    func testBridgedContractProvesSubjectKeyThroughClient() async throws {
        let f = try await fixture(bridged: true)
        let contract = try await signedContract(f)
        let state = try await f.emit.acceptExternallySignedAgreement(contract, for: f.subject)
        XCTAssertEqual(state, .signed)
        let commands = try XCTUnwrap(f.transport).snapshot()
        XCTAssertTrue(commands.contains { $0.command == .sign }, "The host must ask the client to prove the subject key")
    }
}
