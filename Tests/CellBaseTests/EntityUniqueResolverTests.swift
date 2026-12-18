// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@testable import CellBase

/// PDD identitet-og-entitet-retting, skive agent-entitet (G2 2026-12-08), M1 and M2:
/// an entity-unique cell opens for its owner and for a verified same-entity link,
/// never for anyone else; an identity-unique cell stays closed to links.
final class EntityUniqueResolverTests: XCTestCase {
    private var previousVault: IdentityVaultProtocol?
    private let vault = OrganizerAccessTestIdentityVault()
    private let resolver = CellResolver.sharedInstance

    override func setUp() {
        super.setUp()
        previousVault = CellBase.defaultIdentityVault
        CellBase.defaultIdentityVault = vault
    }

    override func tearDown() {
        CellBase.defaultIdentityVault = previousVault
        super.tearDown()
    }

    private func register(_ scope: CellUsageScope) async throws -> String {
        let name = "EntityUnique-\(UUID().uuidString)"
        try await resolver.addCellResolve(name: name, cellScope: scope, identityDomain: "private", type: GeneralCell.self)
        return name
    }

    private func link(_ holder: Identity, to owner: Identity, domains: [String] = ["private"]) async throws -> IdentityLinkCompletionResult {
        let completion = try await makeVerifiedCompletion(
            issuer: owner, holder: holder, domains: domains, scopes: [IdentityLinkScope.sameEntity]
        )
        await IdentityLinkRegistry.shared.register(ownerUUID: owner.uuid, completion: completion)
        return completion
    }

    func testOwnerAndLinkedIdentityShareOneInstanceAndOthersDoNot() async throws {
        let owner = await vault.makeIdentity(displayName: "kjetil-web")
        let agent = await vault.makeIdentity(displayName: "haven-agent")
        let stranger = await vault.makeIdentity(displayName: "stranger")
        defer { Task { await IdentityLinkRegistry.shared.clear(ownerUUID: owner.uuid) } }
        let name = try await register(.entityUnique)

        let ownerCell = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: owner)
        XCTAssertEqual(ownerCell.cellScope, .entityUnique)
        _ = try await link(agent, to: owner)

        let agentCell = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: agent)
        XCTAssertEqual(agentCell.uuid, ownerCell.uuid, "a linked identity opens the entity's instance")
        let again = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: owner)
        XCTAssertEqual(again.uuid, ownerCell.uuid)

        let byUUID = try await resolver.cellAtEndpoint(endpoint: "cell:///\(ownerCell.uuid)", requester: agent)
        XCTAssertEqual(byUUID.uuid, ownerCell.uuid, "a linked identity may open the instance by UUID")

        let strangerCell = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: stranger)
        XCTAssertNotEqual(strangerCell.uuid, ownerCell.uuid, "an unlinked identity gets only its own instance")
        do {
            _ = try await resolver.cellAtEndpoint(endpoint: "cell:///\(ownerCell.uuid)", requester: stranger)
            XCTFail("an unlinked identity must not open the entity's instance by UUID")
        } catch CellSetupError.ownerAuthorityUnavailable {}
    }

    func testRevokedLinkAndOtherDomainDoNotOpenTheInstance() async throws {
        let owner = await vault.makeIdentity(displayName: "kjetil-web")
        let agent = await vault.makeIdentity(displayName: "haven-agent")
        let other = await vault.makeIdentity(displayName: "other-domain-agent")
        defer { Task { await IdentityLinkRegistry.shared.clear(ownerUUID: owner.uuid) } }
        let name = try await register(.entityUnique)
        let ownerCell = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: owner)

        _ = try await link(other, to: owner, domains: ["some-other-domain"])
        do {
            _ = try await resolver.cellAtEndpoint(endpoint: "cell:///\(ownerCell.uuid)", requester: other)
            XCTFail("a link for another domain must not open the instance")
        } catch CellSetupError.ownerAuthorityUnavailable {}

        let completion = try await link(agent, to: owner)
        let linked = try await resolver.cellAtEndpoint(endpoint: "cell:///\(ownerCell.uuid)", requester: agent)
        XCTAssertEqual(linked.uuid, ownerCell.uuid)

        await IdentityLinkRegistry.shared.revoke(
            ownerUUID: owner.uuid, linkID: completion.record.linkID, revokedAt: IdentityLinkProtocolService.iso8601(Date())
        )
        do {
            _ = try await resolver.cellAtEndpoint(endpoint: "cell:///\(ownerCell.uuid)", requester: agent)
            XCTFail("a revoked link must not open the instance")
        } catch CellSetupError.ownerAuthorityUnavailable {}
        let afterRevoke = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: agent)
        XCTAssertNotEqual(afterRevoke.uuid, ownerCell.uuid)
    }

    func testLinkNeverCreatesTheEntityInstance() async throws {
        let owner = await vault.makeIdentity(displayName: "kjetil-web")
        let agent = await vault.makeIdentity(displayName: "haven-agent")
        defer { Task { await IdentityLinkRegistry.shared.clear(ownerUUID: owner.uuid) } }
        let name = try await register(.entityUnique)
        _ = try await link(agent, to: owner)
        do {
            _ = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: agent)
            XCTFail("only the owner creates the entity's instance")
        } catch CellResolverError.cellNotFound {}
    }

    func testIdentityUniqueStaysClosedToLinkedIdentity() async throws {
        let owner = await vault.makeIdentity(displayName: "kjetil-web")
        let agent = await vault.makeIdentity(displayName: "haven-agent")
        defer { Task { await IdentityLinkRegistry.shared.clear(ownerUUID: owner.uuid) } }
        let name = try await register(.identityUnique)
        let ownerCell = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: owner)
        _ = try await link(agent, to: owner)

        let agentCell = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: agent)
        XCTAssertNotEqual(agentCell.uuid, ownerCell.uuid, "identityUnique stays one instance per identity")
        do {
            _ = try await resolver.cellAtEndpoint(endpoint: "cell:///\(ownerCell.uuid)", requester: agent)
            XCTFail("a link must not open an identity-unique cell")
        } catch CellSetupError.ownerAuthorityUnavailable {}
    }

    /// F2: after a restart the registry is empty until the owner's EntityAnchor is loaded.
    /// The resolver loads the owner's persisted anchor itself, so the agent is not refused.
    func testLinkedIdentityIsAdmittedAfterRestartBeforeOwnerReturns() async throws {
        let owner = await vault.makeIdentity(displayName: "kjetil-web")
        let agent = await vault.makeIdentity(displayName: "haven-agent")
        defer { Task { await IdentityLinkRegistry.shared.clear(ownerUUID: owner.uuid) } }
        let name = try await register(.entityUnique)
        let ownerCell = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: owner)
        let completion = try await link(agent, to: owner)

        let anchor = await LinkRestoringAnchorStub(owner: owner)
        anchor.storedRecords = [completion.record]
        anchor.storedOwnerUUID = owner.uuid
        let previousUtility = CellBase.typedCellUtility
        CellBase.typedCellUtility = SingleCellUtility(cell: anchor)
        defer { CellBase.typedCellUtility = previousUtility }
        try await resolver.replaceIdentityNamedCells(
            [name: ownerCell.uuid, CellResolver.entityAnchorReferenceName: anchor.uuid],
            requester: owner
        )

        await IdentityLinkRegistry.shared.clear(ownerUUID: owner.uuid)  // simulated restart
        let hasLinksBefore = await IdentityLinkRegistry.shared.hasLoadedLinks(ownerUUID: owner.uuid)
        XCTAssertFalse(hasLinksBefore)

        let cold = try await resolver.cellAtEndpoint(endpoint: "cell:///\(ownerCell.uuid)", requester: agent)
        XCTAssertEqual(cold.uuid, ownerCell.uuid)
        XCTAssertEqual(anchor.restoreCount, 1, "the owner's anchor restored its own records once")
    }

    /// Vegar seq. 117: after a restart, before the owner returns, the linked agent
    /// asks by NAME. It must get the entity's instance, never a new, empty Cell of
    /// its own.
    func testLinkedIdentityByNameAfterRestartGetsTheEntityInstanceNotANewOne() async throws {
        let owner = await vault.makeIdentity(displayName: "kjetil-web")
        let agent = await vault.makeIdentity(displayName: "haven-agent")
        defer { Task { await IdentityLinkRegistry.shared.clear(ownerUUID: owner.uuid) } }
        let name = try await register(.entityUnique)
        let ownerCell = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: owner)
        let completion = try await link(agent, to: owner)

        let anchor = await LinkRestoringAnchorStub(owner: owner)
        anchor.storedRecords = [completion.record]
        anchor.storedOwnerUUID = owner.uuid
        let previousUtility = CellBase.typedCellUtility
        CellBase.typedCellUtility = SingleCellUtility(cell: anchor)
        defer { CellBase.typedCellUtility = previousUtility }
        try await resolver.replaceIdentityNamedCells(
            [name: ownerCell.uuid, CellResolver.entityAnchorReferenceName: anchor.uuid],
            requester: owner
        )

        await IdentityLinkRegistry.shared.clear(ownerUUID: owner.uuid)  // simulated restart
        let byName = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: agent)
        XCTAssertEqual(byName.uuid, ownerCell.uuid, "the entity's instance, not a new Cell for the agent")
        let agentMappings = await resolver.identityNamedCells(requester: agent)
        XCTAssertNil(agentMappings[agent.uuid]?[name], "no instance was created under the agent's own identity")
    }

    /// An identity without any link is still its own entity and gets its own instance.
    func testUnlinkedIdentityByNameStillGetsItsOwnInstance() async throws {
        let owner = await vault.makeIdentity(displayName: "kjetil-web")
        let stranger = await vault.makeIdentity(displayName: "someone-else")
        let name = try await register(.entityUnique)
        let ownerCell = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: owner)
        let strangerCell = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: stranger)
        XCTAssertNotEqual(strangerCell.uuid, ownerCell.uuid)
    }

    // MARK: - Helpers (same envelope as IdentityLinkRegistryTests)

    private func makeVerifiedCompletion(
        issuer: Identity, holder: Identity, domains: [String], scopes: [String]
    ) async throws -> IdentityLinkCompletionResult {
        let envelope = try await makeEnvelope(issuer: issuer, holder: holder, domains: domains, scopes: scopes)
        return try await IdentityLinkProtocolService.verifyCompletion(envelope)
    }

    private func makeEnvelope(
        issuer: Identity, holder: Identity, domains: [String], scopes: [String]
    ) async throws -> IdentityLinkCompletionEnvelope {
        let now = Date()
        let descriptor = try IdentityLinkProtocolService.descriptor(for: holder)
        var request = IdentityEnrollmentRequest(
            requestID: "request-\(UUID().uuidString)",
            entityBinding: EntityBindingDescriptor(
                mode: .localEntityAnchor, entityAnchorReference: "cell:///EntityAnchor", audience: "staging.haven.digipomps.org"
            ),
            newIdentity: descriptor,
            requestedDomains: domains,
            requestedIdentityContexts: ["binding"],
            requestedScopes: scopes,
            audience: "staging.haven.digipomps.org",
            origin: "https://staging.haven.digipomps.org",
            createdAt: IdentityLinkProtocolService.iso8601(now),
            expiresAt: IdentityLinkProtocolService.iso8601(now.addingTimeInterval(600)),
            nonce: Data((0..<32).map(UInt8.init)),
            platform: "ios",
            deviceLabel: "HAVEN-appen"
        )
        let payload = try request.canonicalPayloadData()
        let maybeSignature = try await holder.sign(data: payload)
        let signature = try XCTUnwrap(maybeSignature)
        request.proof = IdentityEnrollmentRequestProof(
            byIdentityUUID: holder.uuid, algorithm: descriptor.algorithm, curveType: descriptor.curveType, signature: signature
        )
        let approval = try await IdentityLinkProtocolService.approveEnrollmentRequest(
            request, issuerIdentity: issuer, createdAt: now, expiresAt: now.addingTimeInterval(300), jti: "jti-\(UUID().uuidString)"
        )
        let credential = try await IdentityLinkProtocolService.issueSameEntityCredential(
            request: request, approval: approval, issuerIdentity: issuer, validUntil: now.addingTimeInterval(600), revocationReference: nil
        )
        let challenge = Data("verifier-challenge-32-bytes-2026".utf8)
        let presentation = try await IdentityLinkProtocolService.makeVerifierBoundPresentation(
            credential: credential, holderIdentity: holder, challenge: challenge, domain: "staging.haven.digipomps.org"
        )
        return IdentityLinkCompletionEnvelope(
            request: request, approval: approval, sameEntityCredential: credential, presentation: presentation,
            issuerIdentity: try IdentityLinkProtocolService.descriptor(for: issuer),
            expectedAudience: request.audience, expectedOrigin: request.origin,
            expectedPresentationChallenge: challenge, expectedPresentationDomain: "staging.haven.digipomps.org"
        )
    }
}

/// Stands in for EntityAnchorCell: restores its stored link records when made runtime ready.
private final class LinkRestoringAnchorStub: GeneralCell {
    var storedRecords: [IdentityLinkRecord] = []
    var storedOwnerUUID = ""
    private(set) var restoreCount = 0

    override func installCellRuntimeBindingsForAccess() async throws {
        restoreCount += 1
        await IdentityLinkRegistry.shared.restore(ownerUUID: storedOwnerUUID, records: storedRecords)
    }
}

private final class SingleCellUtility: TypedCellProtocol {
    private let cell: Emit?
    init(cell: Emit) { self.cell = cell }
    required init(storage: CellStorage) { cell = nil }
    func loadTypedEmitCell(with uuid: String) -> Emit? { cell?.uuid == uuid ? cell : nil }
    func loadTypedEmitCell(at path: String) -> Emit? { cell }
    func storeAsTypedCell(cellName: String, cell: Codable, uuid: String) {}
    func storeAsTypedCell(cellName: String, cell: Codable, uuid: String, options: CellStorageWriteOptions) {}
}
