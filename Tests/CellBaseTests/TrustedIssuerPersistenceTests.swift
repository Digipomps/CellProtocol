// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@testable import CellBase

/// Keeps the coded cells in memory so the suite runs wherever CellBase does,
/// without a platform file store.
private final class InMemoryTypedCellStorage: CellStorage, @unchecked Sendable {
    enum StorageError: Error {
        case missing
        case notAnEmitCell
    }

    private let lock = NSLock()
    private var dataByUUID: [String: Data] = [:]

    func loadEmitCell(with uuid: String, decoder: CellJSONCoder) throws -> Emit {
        lock.lock()
        let data = dataByUUID[uuid]
        lock.unlock()
        guard let data else {
            throw StorageError.missing
        }
        guard let cell = try decoder.decodeEmitCell(from: data) else {
            throw StorageError.notAnEmitCell
        }
        return cell
    }

    func loadEmitCell(at path: String, decoder: CellJSONCoder) throws -> Emit {
        try loadEmitCell(with: path, decoder: decoder)
    }

    func storeCell(cellName: String, cell: Codable, uuid: String) throws {
        let data = try CellJSONCoder.encodeCell(cellClassName: cellName, cell: cell)
        lock.lock()
        dataByUUID[uuid] = data
        lock.unlock()
    }
}

/// `trustedIssuers.issuer.addContext` merges instead of replacing, and every
/// accepted registry mutation reaches storage without waiting for eviction.
final class TrustedIssuerPersistenceTests: XCTestCase {
    private static let addContextKey = "trustedIssuers.issuer.addContext"
    private static let issuerID = "did:key:z6MkTrustedIssuerPersistenceExample"

    private var previousVault: IdentityVaultProtocol?
    private var previousResolver: CellResolverProtocol?
    private var previousDebugFlag = false
    private var previousExploreMode: CellBase.ExploreContractEnforcementMode = .permissive
    private var previousTypedUtility: TypedCellProtocol?
    private var previousResolverTypedUtility: TypedCellUtility?

    override func setUp() {
        super.setUp()
        previousVault = CellBase.defaultIdentityVault
        previousResolver = CellBase.defaultCellResolver
        previousDebugFlag = CellBase.debugValidateAccessForEverything
        previousExploreMode = CellBase.exploreContractEnforcementMode
        previousTypedUtility = CellBase.typedCellUtility
        previousResolverTypedUtility = CellResolver.sharedInstance.tcUtility

        CellBase.debugValidateAccessForEverything = false
        CellBase.exploreContractEnforcementMode = .strict
    }

    override func tearDown() {
        CellBase.defaultIdentityVault = previousVault
        CellBase.defaultCellResolver = previousResolver
        CellBase.debugValidateAccessForEverything = previousDebugFlag
        CellBase.exploreContractEnforcementMode = previousExploreMode
        CellBase.typedCellUtility = previousTypedUtility
        CellResolver.sharedInstance.tcUtility = previousResolverTypedUtility
        super.tearDown()
    }

    func testTwoConsumersAddingTwoContextsBothSurvive() async throws {
        let (cell, owner) = try await makeCellWithIssuer(contexts: ["baseline"])

        // Each consumer lists the same issuer for its own context. With
        // `issuer.upsert` the second write would replace the first.
        async let first = cell.set(
            keypath: Self.addContextKey,
            value: .object([
                "issuerId": .string(Self.issuerID),
                "contextId": .string("consumer-a")
            ]),
            requester: owner
        )
        async let second = cell.set(
            keypath: Self.addContextKey,
            value: .object([
                "issuerId": .string(Self.issuerID),
                "contextId": .string("consumer-b")
            ]),
            requester: owner
        )
        let results = try await [first, second]
        for result in results {
            guard case .object = result else {
                return XCTFail("Expected the merged issuer profile, got \(String(describing: result))")
            }
        }

        let profile = try await issuerProfile(in: cell, requester: owner)
        XCTAssertEqual(
            profile["contexts"],
            .list([.string("baseline"), .string("consumer-a"), .string("consumer-b")])
        )
        // The merge leaves the rest of the profile as it was stated.
        XCTAssertEqual(profile["displayName"], .string("Example issuer"))
        XCTAssertEqual(profile["issuerKind"], .string("institution"))
        XCTAssertEqual(profile["baseWeight"], .float(0.8))
        XCTAssertEqual(profile["status"], .string("active"))

        // Adding a context that is already listed is accepted and changes nothing.
        let repeated = try await cell.set(
            keypath: Self.addContextKey,
            value: .object([
                "issuerId": .string(Self.issuerID),
                "contextId": .string("consumer-a")
            ]),
            requester: owner
        )
        guard case let .object(repeatedProfile) = repeated else {
            return XCTFail("Expected the issuer profile for a repeated context")
        }
        XCTAssertEqual(
            repeatedProfile["contexts"],
            .list([.string("baseline"), .string("consumer-a"), .string("consumer-b")])
        )
    }

    func testAddContextForUnknownIssuerIsRefused() async throws {
        let (cell, owner) = try await makeCellWithIssuer(contexts: ["baseline"])

        let result = try await cell.set(
            keypath: Self.addContextKey,
            value: .object([
                "issuerId": .string("did:key:z6MkNeverListed"),
                "contextId": .string("consumer-a")
            ]),
            requester: owner
        )
        XCTAssertEqual(result, .string("error: issuer not found"))

        let missingContext = try await cell.set(
            keypath: Self.addContextKey,
            value: .object(["issuerId": .string(Self.issuerID)]),
            requester: owner
        )
        XCTAssertEqual(missingContext, .string("error: missing contextId"))

        // A refusal creates no profile and leaves the listed one untouched.
        let issuers = try await cell.get(keypath: "trustedIssuers.issuers", requester: owner)
        guard case let .list(issuerList) = issuers else {
            return XCTFail("Expected the issuer list")
        }
        XCTAssertEqual(issuerList.count, 1)
        let profile = try await issuerProfile(in: cell, requester: owner)
        XCTAssertEqual(profile["contexts"], .list([.string("baseline")]))
    }

    func testAddContextFromNonOwnerIsRefused() async throws {
        let vault = Curve25519TestIdentityVault()
        CellBase.defaultIdentityVault = vault
        let owner = await vault.makeIdentity(displayName: "registry-owner")
        let outsider = await vault.makeIdentity(displayName: "registry-outsider")
        let cell = try await makeCellWithIssuer(owner: owner, contexts: ["baseline"])

        let decision = await cell.authorizationDecision(
            requestedAccess: "-w--",
            at: Self.addContextKey,
            for: outsider
        )
        XCTAssertFalse(decision.allowed)

        let result = try await cell.set(
            keypath: Self.addContextKey,
            value: .object([
                "issuerId": .string(Self.issuerID),
                "contextId": .string("consumer-a")
            ]),
            requester: outsider
        )
        XCTAssertEqual(result, .string("denied"))

        let profile = try await issuerProfile(in: cell, requester: owner)
        XCTAssertEqual(profile["contexts"], .list([.string("baseline")]))
    }

    func testMergedContextsSurviveEncodeAndDecode() async throws {
        let (cell, owner) = try await makeCellWithIssuer(contexts: ["baseline"])
        for context in ["consumer-a", "consumer-b"] {
            _ = try await cell.set(
                keypath: Self.addContextKey,
                value: .object([
                    "issuerId": .string(Self.issuerID),
                    "contextId": .string(context)
                ]),
                requester: owner
            )
        }

        let restored = try JSONDecoder().decode(
            TrustedIssuerCell.self,
            from: JSONEncoder().encode(cell)
        )
        let profile = try await issuerProfile(in: restored, requester: owner)
        XCTAssertEqual(
            profile["contexts"],
            .list([.string("baseline"), .string("consumer-a"), .string("consumer-b")])
        )
        XCTAssertEqual(profile["baseWeight"], .float(0.8))

        // The restored cell keeps merging on top of what it was told before.
        let afterRestart = try await restored.set(
            keypath: Self.addContextKey,
            value: .object([
                "issuerId": .string(Self.issuerID),
                "contextId": .string("consumer-c")
            ]),
            requester: owner
        )
        guard case let .object(afterRestartProfile) = afterRestart else {
            return XCTFail("Expected the merged issuer profile after restore")
        }
        XCTAssertEqual(
            afterRestartProfile["contexts"],
            .list([
                .string("baseline"),
                .string("consumer-a"),
                .string("consumer-b"),
                .string("consumer-c")
            ])
        )
    }

    func testAcceptedMutationsArePersistedWithoutWaitingForEviction() async throws {
        let utility = try useInMemoryStorage()
        let vault = MockIdentityVault()
        CellBase.defaultIdentityVault = vault
        CellBase.defaultCellResolver = CellResolver.sharedInstance
        let resolvedOwner = await vault.identity(for: "private", makeNewIfNotFound: true)
        let owner = try XCTUnwrap(resolvedOwner)
        let cell = await TrustedIssuerCell(owner: owner)
        cell.persistancy = .persistant

        XCTAssertNil(utility.loadTypedEmitCell(with: cell.uuid), "Nothing is stored before a mutation")

        try await upsertIssuer(in: cell, owner: owner, contexts: ["baseline"])
        var stored = try storedCell(for: cell, in: utility)
        var profile = try await issuerProfile(in: stored, requester: owner)
        XCTAssertEqual(profile["contexts"], .list([.string("baseline")]))

        let added = try await cell.set(
            keypath: Self.addContextKey,
            value: .object([
                "issuerId": .string(Self.issuerID),
                "contextId": .string("consumer-a")
            ]),
            requester: owner
        )
        guard case .object = added else {
            return XCTFail("Expected the merged issuer profile, got \(String(describing: added))")
        }
        stored = try storedCell(for: cell, in: utility)
        profile = try await issuerProfile(in: stored, requester: owner)
        XCTAssertEqual(profile["contexts"], .list([.string("baseline"), .string("consumer-a")]))

        let policy = try await cell.set(
            keypath: "trustedIssuers.policy.upsert",
            value: .object([
                "contextId": .string("consumer-a"),
                "maximumCredentialAgeSeconds": .float(3_600)
            ]),
            requester: owner
        )
        guard case .object = policy else {
            return XCTFail("Expected the stored policy, got \(String(describing: policy))")
        }
        stored = try storedCell(for: cell, in: utility)
        var policies = try await stored.get(keypath: "trustedIssuers.policies", requester: owner)
        guard case let .list(storedPolicies) = policies else {
            return XCTFail("Expected the stored policy list")
        }
        XCTAssertEqual(storedPolicies.count, 1)

        // A refused write is not an accepted mutation and stores nothing new.
        let refused = try await cell.set(
            keypath: Self.addContextKey,
            value: .object([
                "issuerId": .string("did:key:z6MkNeverListed"),
                "contextId": .string("consumer-b")
            ]),
            requester: owner
        )
        XCTAssertEqual(refused, .string("error: issuer not found"))

        _ = try await cell.set(
            keypath: "trustedIssuers.policy.delete",
            value: .object(["contextId": .string("consumer-a")]),
            requester: owner
        )
        _ = try await cell.set(
            keypath: "trustedIssuers.issuer.delete",
            value: .object(["issuerId": .string(Self.issuerID)]),
            requester: owner
        )
        stored = try storedCell(for: cell, in: utility)
        policies = try await stored.get(keypath: "trustedIssuers.policies", requester: owner)
        XCTAssertEqual(policies, .list([]))
        let issuers = try await stored.get(keypath: "trustedIssuers.issuers", requester: owner)
        XCTAssertEqual(issuers, .list([]))
    }

    func testEphemeralCellDoesNotWriteToStorage() async throws {
        let utility = try useInMemoryStorage()
        let vault = MockIdentityVault()
        CellBase.defaultIdentityVault = vault
        CellBase.defaultCellResolver = CellResolver.sharedInstance
        let resolvedOwner = await vault.identity(for: "private", makeNewIfNotFound: true)
        let owner = try XCTUnwrap(resolvedOwner)
        let cell = await TrustedIssuerCell(owner: owner)

        try await upsertIssuer(in: cell, owner: owner, contexts: ["baseline"])

        XCTAssertNil(utility.loadTypedEmitCell(with: cell.uuid))
    }

    // MARK: - Helpers

    private func makeCellWithIssuer(contexts: [String]) async throws -> (TrustedIssuerCell, Identity) {
        let vault = Curve25519TestIdentityVault()
        CellBase.defaultIdentityVault = vault
        let owner = await vault.makeIdentity(displayName: "registry-owner")
        let cell = try await makeCellWithIssuer(owner: owner, contexts: contexts)
        return (cell, owner)
    }

    private func makeCellWithIssuer(owner: Identity, contexts: [String]) async throws -> TrustedIssuerCell {
        let cell = await TrustedIssuerCell(owner: owner)
        try await upsertIssuer(in: cell, owner: owner, contexts: contexts)
        return cell
    }

    private func upsertIssuer(in cell: TrustedIssuerCell, owner: Identity, contexts: [String]) async throws {
        let result = try await cell.set(
            keypath: "trustedIssuers.issuer.upsert",
            value: .object([
                "issuerId": .string(Self.issuerID),
                "displayName": .string("Example issuer"),
                "issuerKind": .string("institution"),
                "baseWeight": .float(0.8),
                "contexts": .list(contexts.map { .string($0) })
            ]),
            requester: owner
        )
        guard case .object = result else {
            return XCTFail("Expected the stored issuer profile, got \(String(describing: result))")
        }
    }

    private func issuerProfile(in cell: TrustedIssuerCell, requester: Identity) async throws -> Object {
        let issuers = try await cell.get(keypath: "trustedIssuers.issuers", requester: requester)
        guard case let .list(issuerList) = issuers else {
            XCTFail("Expected the issuer list, got \(String(describing: issuers))")
            return [:]
        }
        for entry in issuerList {
            if case let .object(profile) = entry, profile["issuerId"] == .string(Self.issuerID) {
                return profile
            }
        }
        XCTFail("Issuer \(Self.issuerID) is not listed")
        return [:]
    }

    private func useInMemoryStorage() throws -> TypedCellUtility {
        let utility = TypedCellUtility(storage: InMemoryTypedCellStorage())
        try utility.register(name: "TrustedIssuerCell", type: TrustedIssuerCell.self)
        CellBase.typedCellUtility = utility
        CellResolver.sharedInstance.tcUtility = utility
        return utility
    }

    private func storedCell(for cell: TrustedIssuerCell, in utility: TypedCellUtility) throws -> TrustedIssuerCell {
        let stored = try XCTUnwrap(
            utility.loadTypedEmitCell(with: cell.uuid) as? TrustedIssuerCell,
            "The accepted mutation must be readable from storage"
        )
        XCTAssertFalse(stored === cell)
        return stored
    }
}
