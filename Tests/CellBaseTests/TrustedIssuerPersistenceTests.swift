// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@testable import CellBase

/// Keeps the coded cells in memory so the suite runs wherever CellBase does,
/// without a platform file store. It can fail writes and hold one write
/// between its encode and its commit, the way a slow file write would.
private final class InMemoryTypedCellStorage: CellStorage, @unchecked Sendable {
    enum StorageError: Error {
        case missing
        case notAnEmitCell
        case writeRefused
    }

    private let lock = NSLock()
    private var dataByUUID: [String: Data] = [:]
    private var writesToRefuse = 0
    private var holdNextWrite = false
    private var committedWrites = 0
    private var isHoldingWrite = false
    private let overtaken = DispatchSemaphore(value: 0)

    func loadEmitCell(with uuid: String, decoder: CellJSONCoder) throws -> Emit {
        guard let data = data(for: uuid) else {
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
        lock.lock()
        if writesToRefuse > 0 {
            writesToRefuse -= 1
            lock.unlock()
            throw StorageError.writeRefused
        }
        lock.unlock()

        // Like a file store: the bytes are fixed here, the commit comes later.
        let data = try CellJSONCoder.encodeCell(cellClassName: cellName, cell: cell)

        lock.lock()
        if holdNextWrite {
            holdNextWrite = false
            isHoldingWrite = true
            lock.unlock()
            // Give a later write the chance to commit first. An ordered
            // writer never does, so the wait simply runs out.
            _ = overtaken.wait(timeout: .now() + 0.5)
            lock.lock()
            isHoldingWrite = false
        }
        dataByUUID[uuid] = data
        committedWrites += 1
        let anotherWriteIsHeld = isHoldingWrite
        lock.unlock()
        if anotherWriteIsHeld {
            overtaken.signal()
        }
    }

    func data(for uuid: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return dataByUUID[uuid]
    }

    func setData(_ data: Data, for uuid: String) {
        lock.lock()
        dataByUUID[uuid] = data
        lock.unlock()
    }

    var writeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return committedWrites
    }

    func refuseNextWrites(_ count: Int) {
        lock.lock()
        writesToRefuse = count
        lock.unlock()
    }

    func holdNextWriteAfterEncoding() {
        lock.lock()
        holdNextWrite = true
        lock.unlock()
    }

    var holdsAWrite: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isHoldingWrite
    }
}

private final class DiagnosticMessages: @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [String] = []

    func append(_ message: String) {
        lock.lock()
        messages.append(message)
        lock.unlock()
    }

    var all: [String] {
        lock.lock()
        defer { lock.unlock() }
        return messages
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
    private var previousLogDomains: Set<CellBase.DiagnosticLogDomain> = []
    private var previousLogHandler: ((CellBase.DiagnosticLogDomain, String) -> Void)?
    private var storage = InMemoryTypedCellStorage()

    override func setUp() {
        super.setUp()
        previousVault = CellBase.defaultIdentityVault
        previousResolver = CellBase.defaultCellResolver
        previousDebugFlag = CellBase.debugValidateAccessForEverything
        previousExploreMode = CellBase.exploreContractEnforcementMode
        previousTypedUtility = CellBase.typedCellUtility
        previousResolverTypedUtility = CellResolver.sharedInstance.tcUtility
        previousLogDomains = CellBase.enabledDiagnosticLogDomains
        previousLogHandler = CellBase.diagnosticLogHandler
        storage = InMemoryTypedCellStorage()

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
        CellBase.enabledDiagnosticLogDomains = previousLogDomains
        CellBase.diagnosticLogHandler = previousLogHandler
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

    func testAddContextFromContractHolderWithWriteGrantIsRefused() async throws {
        let vault = Curve25519TestIdentityVault()
        CellBase.defaultIdentityVault = vault
        let owner = await vault.makeIdentity(displayName: "registry-owner")
        let holder = await vault.makeIdentity(displayName: "registry-contract-holder")
        let cell = try await makeCellWithIssuer(owner: owner, contexts: ["baseline"])

        // The holder signs an agreement whose grants cover the registry
        // subtree and the new key itself, so the ordinary access check passes.
        let grants = [
            Grant(keypath: "trustedIssuers", permission: "rw--"),
            Grant(keypath: Self.addContextKey, permission: "rw--"),
            Grant(keypath: "trustedIssuers.policy.upsert", permission: "rw--")
        ]
        for grant in grants where cell.agreementTemplate.checkGrant(requestedGrant: grant) == false {
            cell.agreementTemplate.addGrant(grant)
        }
        let agreement = Agreement(owner: owner)
        agreement.grants = grants
        // The owner approves the contract; the holder is still not the owner.
        let admission = await cell.addAgreement(agreement, for: holder, authorizedBy: owner)
        XCTAssertEqual(admission, .signed)

        let decision = await cell.authorizationDecision(
            requestedAccess: "-w--",
            at: Self.addContextKey,
            for: holder
        )
        XCTAssertTrue(decision.allowed, "The holder must pass the ordinary access check for this test to mean anything")

        // The same holder can use a key that is not owner-only.
        let policy = try await cell.set(
            keypath: "trustedIssuers.policy.upsert",
            value: .object([
                "contextId": .string("consumer-a"),
                "maximumCredentialAgeSeconds": .float(3_600)
            ]),
            requester: holder
        )
        guard case .object = policy else {
            return XCTFail("Expected the grant to admit policy.upsert, got \(String(describing: policy))")
        }

        let result = try await cell.set(
            keypath: Self.addContextKey,
            value: .object([
                "issuerId": .string(Self.issuerID),
                "contextId": .string("consumer-a")
            ]),
            requester: holder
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

    func testEachAcceptedMutationKindReachesStorageOnItsOwn() async throws {
        let utility = try useInMemoryStorage()
        let (cell, owner) = try await makePersistentCell()
        try await upsertIssuer(in: cell, owner: owner, contexts: ["baseline"])

        _ = try await cell.set(
            keypath: "trustedIssuers.policy.upsert",
            value: .object([
                "contextId": .string("baseline"),
                "maximumCredentialAgeSeconds": .float(3_600)
            ]),
            requester: owner
        )
        var stored = try storedCell(for: cell, in: utility)
        var policies = try await stored.get(keypath: "trustedIssuers.policies", requester: owner)
        guard case let .list(storedPolicies) = policies else {
            return XCTFail("Expected the stored policy list")
        }
        XCTAssertEqual(storedPolicies.count, 1)

        // policy.delete is read back before any other mutation writes.
        let deleted = try await cell.set(
            keypath: "trustedIssuers.policy.delete",
            value: .object(["contextId": .string("baseline")]),
            requester: owner
        )
        XCTAssertEqual(deleted, .object(["contextId": .string("baseline"), "removed": .bool(true)]))
        stored = try storedCell(for: cell, in: utility)
        policies = try await stored.get(keypath: "trustedIssuers.policies", requester: owner)
        XCTAssertEqual(policies, .list([]))

        let published = try await cell.set(
            keypath: "trustedIssuers.attestation.publish",
            value: .object([
                "attestationId": .string("attestation-1"),
                "subjectIssuerId": .string(Self.issuerID),
                "contextId": .string("baseline")
            ]),
            requester: owner
        )
        guard case .object = published else {
            return XCTFail("Expected the published attestation, got \(String(describing: published))")
        }
        stored = try storedCell(for: cell, in: utility)
        var attestation = try await storedAttestation("attestation-1", in: stored, requester: owner)
        XCTAssertEqual(attestation["status"], .string("active"))

        let revoked = try await cell.set(
            keypath: "trustedIssuers.attestation.revoke",
            value: .object(["attestationId": .string("attestation-1")]),
            requester: owner
        )
        guard case .object = revoked else {
            return XCTFail("Expected the revoked attestation, got \(String(describing: revoked))")
        }
        stored = try storedCell(for: cell, in: utility)
        attestation = try await storedAttestation("attestation-1", in: stored, requester: owner)
        XCTAssertEqual(attestation["status"], .string("revoked"), "A revocation must not live in memory only")
    }

    func testSlowerEarlierWriteDoesNotReplaceANewerSnapshot() async throws {
        let utility = try useInMemoryStorage()
        let (cell, owner) = try await makePersistentCell()
        try await upsertIssuer(in: cell, owner: owner, contexts: ["baseline"])

        // The first consumer's write is encoded and then held before it
        // commits; the second consumer's call arrives while it is held.
        storage.holdNextWriteAfterEncoding()
        let first = Task {
            try await cell.set(
                keypath: Self.addContextKey,
                value: .object([
                    "issuerId": .string(Self.issuerID),
                    "contextId": .string("consumer-a")
                ]),
                requester: owner
            )
        }
        try await waitUntilAWriteIsHeld()
        let second = try await cell.set(
            keypath: Self.addContextKey,
            value: .object([
                "issuerId": .string(Self.issuerID),
                "contextId": .string("consumer-b")
            ]),
            requester: owner
        )
        guard case .object = second else {
            return XCTFail("Expected the merged issuer profile, got \(String(describing: second))")
        }
        _ = try await first.value

        let stored = try storedCell(for: cell, in: utility)
        let profile = try await issuerProfile(in: stored, requester: owner)
        XCTAssertEqual(
            profile["contexts"],
            .list([.string("baseline"), .string("consumer-a"), .string("consumer-b")]),
            "Both consumers' contexts must be in storage, not only in memory"
        )
    }

    func testSlowerEarlierWriteDoesNotBringBackADeletedIssuer() async throws {
        let utility = try useInMemoryStorage()
        let (cell, owner) = try await makePersistentCell()
        try await upsertIssuer(in: cell, owner: owner, contexts: ["baseline"])

        storage.holdNextWriteAfterEncoding()
        let first = Task {
            try await cell.set(
                keypath: Self.addContextKey,
                value: .object([
                    "issuerId": .string(Self.issuerID),
                    "contextId": .string("consumer-a")
                ]),
                requester: owner
            )
        }
        try await waitUntilAWriteIsHeld()
        let deleted = try await cell.set(
            keypath: "trustedIssuers.issuer.delete",
            value: .object(["issuerId": .string(Self.issuerID)]),
            requester: owner
        )
        XCTAssertEqual(deleted, .object(["issuerId": .string(Self.issuerID), "removed": .bool(true)]))
        _ = try await first.value

        let stored = try storedCell(for: cell, in: utility)
        let issuers = try await stored.get(keypath: "trustedIssuers.issuers", requester: owner)
        XCTAssertEqual(issuers, .list([]), "The deleted issuer must not return from storage")
    }

    func testRepeatedDeleteRepairsAFailedWrite() async throws {
        let utility = try useInMemoryStorage()
        let (cell, owner) = try await makePersistentCell()
        try await upsertIssuer(in: cell, owner: owner, contexts: ["baseline"])
        _ = try await cell.set(
            keypath: "trustedIssuers.policy.upsert",
            value: .object([
                "contextId": .string("baseline"),
                "maximumCredentialAgeSeconds": .float(3_600)
            ]),
            requester: owner
        )

        // Both deletes are accepted in memory while storage refuses the writes.
        storage.refuseNextWrites(2)
        _ = try await cell.set(
            keypath: "trustedIssuers.issuer.delete",
            value: .object(["issuerId": .string(Self.issuerID)]),
            requester: owner
        )
        _ = try await cell.set(
            keypath: "trustedIssuers.policy.delete",
            value: .object(["contextId": .string("baseline")]),
            requester: owner
        )
        var stored = try storedCell(for: cell, in: utility)
        var issuers = try await stored.get(keypath: "trustedIssuers.issuers", requester: owner)
        guard case let .list(staleIssuers) = issuers else {
            return XCTFail("Expected the stored issuer list")
        }
        XCTAssertEqual(staleIssuers.count, 1, "The refused writes left the old snapshot in storage")

        // Storage works again. Repeating the issuer delete finds nothing to
        // remove in memory and still makes the deletion durable.
        let repeated = try await cell.set(
            keypath: "trustedIssuers.issuer.delete",
            value: .object(["issuerId": .string(Self.issuerID)]),
            requester: owner
        )
        XCTAssertEqual(repeated, .object(["issuerId": .string(Self.issuerID), "removed": .bool(false)]))
        stored = try storedCell(for: cell, in: utility)
        issuers = try await stored.get(keypath: "trustedIssuers.issuers", requester: owner)
        XCTAssertEqual(issuers, .list([]))

        // The same holds for a repeated policy delete on its own.
        _ = try await cell.set(
            keypath: "trustedIssuers.policy.upsert",
            value: .object([
                "contextId": .string("second"),
                "maximumCredentialAgeSeconds": .float(3_600)
            ]),
            requester: owner
        )
        storage.refuseNextWrites(1)
        _ = try await cell.set(
            keypath: "trustedIssuers.policy.delete",
            value: .object(["contextId": .string("second")]),
            requester: owner
        )
        let repeatedPolicy = try await cell.set(
            keypath: "trustedIssuers.policy.delete",
            value: .object(["contextId": .string("second")]),
            requester: owner
        )
        XCTAssertEqual(repeatedPolicy, .object(["contextId": .string("second"), "removed": .bool(false)]))
        stored = try storedCell(for: cell, in: utility)
        let policies = try await stored.get(keypath: "trustedIssuers.policies", requester: owner)
        XCTAssertEqual(policies, .list([]))
    }

    func testUnreadableStoredStateIsNotReplacedByTheNextMutation() async throws {
        let utility = try useInMemoryStorage()
        let (cell, owner) = try await makePersistentCell()
        try await upsertIssuer(in: cell, owner: owner, contexts: ["baseline"])
        _ = try await cell.set(
            keypath: "trustedIssuers.policy.upsert",
            value: .object([
                "contextId": .string("baseline"),
                "maximumCredentialAgeSeconds": .float(3_600)
            ]),
            requester: owner
        )

        // Make the stored issuer map unreadable for this build while the
        // rest of the snapshot stays intact.
        let intact = try XCTUnwrap(storage.data(for: cell.uuid))
        let damaged = try Self.replacingValue(forKey: "issuersById", with: "written by another build", in: intact)
        XCTAssertNotEqual(damaged, intact, "The stored snapshot must contain an issuer map to damage")
        storage.setData(damaged, for: cell.uuid)

        let reloaded = try storedCell(for: cell, in: utility)
        XCTAssertEqual(reloaded.persistancy, .persistant)
        let issuers = try await reloaded.get(keypath: "trustedIssuers.issuers", requester: owner)
        XCTAssertEqual(issuers, .list([]), "The unreadable map loads as empty")
        let policies = try await reloaded.get(keypath: "trustedIssuers.policies", requester: owner)
        guard case let .list(loadedPolicies) = policies else {
            return XCTFail("Expected the policy list")
        }
        XCTAssertEqual(loadedPolicies.count, 1, "The readable part still loads")

        let accepted = try await reloaded.set(
            keypath: "trustedIssuers.policy.upsert",
            value: .object([
                "contextId": .string("unrelated"),
                "maximumCredentialAgeSeconds": .float(3_600)
            ]),
            requester: owner
        )
        guard case .object = accepted else {
            return XCTFail("Expected the policy, got \(String(describing: accepted))")
        }
        XCTAssertEqual(
            storage.data(for: cell.uuid),
            damaged,
            "A cell that could not read its stored issuers must not write an empty issuer map over them"
        )
    }

    func testPersistentCellWithoutAResolverSaysSo() async throws {
        let utility = try useInMemoryStorage()
        let (cell, owner) = try await makePersistentCell()
        CellBase.defaultCellResolver = nil
        let messages = DiagnosticMessages()
        CellBase.enabledDiagnosticLogDomains = [.lifecycle]
        CellBase.diagnosticLogHandler = { _, text in messages.append(text) }

        try await upsertIssuer(in: cell, owner: owner, contexts: ["baseline"])

        XCTAssertNil(utility.loadTypedEmitCell(with: cell.uuid))
        XCTAssertTrue(
            messages.all.contains { $0.contains(cell.uuid) && $0.contains("no resolver") },
            "A persistent cell that can not be stored must leave a trace, got \(messages.all)"
        )
    }

    /// A host that seeds its registry on every start (CellScaffold's payment
    /// bootstrap restates one policy and one issuer) must not rewrite the
    /// stored Cell when the seed matches what is stored.
    func testRestatingTheStoredRegistryOnStartDoesNotRewriteTheStoredCell() async throws {
        let utility = try useInMemoryStorage()
        let (cell, owner) = try await makePersistentCell()
        try await seedLikeAHostStart(cell, owner: owner)
        let storedBeforeStart = try XCTUnwrap(storage.data(for: cell.uuid))
        let storedIssuer = try await issuerProfile(in: cell, requester: owner)

        // A later start: the Cell comes back from storage and is seeded again.
        // The pause makes a fresh `updatedAt` differ from the stored one.
        try await Task.sleep(nanoseconds: 20_000_000)
        let restarted = try storedCell(for: cell, in: utility)
        let writesBeforeStart = storage.writeCount
        try await seedLikeAHostStart(restarted, owner: owner)

        XCTAssertEqual(storage.writeCount, writesBeforeStart, "An unchanged registry must not be written")
        XCTAssertEqual(
            storage.data(for: cell.uuid),
            storedBeforeStart,
            "A start that restates the stored registry must leave the stored bytes as they were"
        )
        let restatedIssuer = try await issuerProfile(in: restarted, requester: owner)
        XCTAssertEqual(restatedIssuer["updatedAt"], storedIssuer["updatedAt"])

        // Adding a context that is already listed changes nothing either.
        _ = try await restarted.set(
            keypath: Self.addContextKey,
            value: .object([
                "issuerId": .string(Self.issuerID),
                "contextId": .string("payment-context")
            ]),
            requester: owner
        )
        XCTAssertEqual(storage.writeCount, writesBeforeStart)
        XCTAssertEqual(storage.data(for: cell.uuid), storedBeforeStart)
    }

    func testRestatedRegistryStillRepairsAStaleStoredSnapshot() async throws {
        let utility = try useInMemoryStorage()
        let (cell, owner) = try await makePersistentCell()
        // The first seed is accepted in memory while storage refuses it.
        storage.refuseNextWrites(2)
        try await seedLikeAHostStart(cell, owner: owner)
        XCTAssertNil(storage.data(for: cell.uuid))

        // Restating it is how the host repairs the write.
        try await seedLikeAHostStart(cell, owner: owner)
        let stored = try storedCell(for: cell, in: utility)
        let profile = try await issuerProfile(in: stored, requester: owner)
        XCTAssertEqual(profile["contexts"], .list([.string("payment-context")]))
        let policies = try await stored.get(keypath: "trustedIssuers.policies", requester: owner)
        guard case let .list(storedPolicies) = policies else {
            return XCTFail("Expected the stored policy list")
        }
        XCTAssertEqual(storedPolicies.count, 1)
    }

    func testChangedIssuerProfileIsStillWritten() async throws {
        let utility = try useInMemoryStorage()
        let (cell, owner) = try await makePersistentCell()
        try await seedLikeAHostStart(cell, owner: owner)
        let writes = storage.writeCount

        let changed = try await cell.set(
            keypath: "trustedIssuers.issuer.upsert",
            value: .object([
                "issuerId": .string(Self.issuerID),
                "displayName": .string("Renamed issuer"),
                "issuerKind": .string("payment-gate"),
                "baseWeight": .float(1.0),
                "contexts": .list([.string("payment-context")])
            ]),
            requester: owner
        )
        guard case .object = changed else {
            return XCTFail("Expected the stored issuer profile, got \(String(describing: changed))")
        }
        XCTAssertEqual(storage.writeCount, writes + 1)
        let stored = try storedCell(for: cell, in: utility)
        let profile = try await issuerProfile(in: stored, requester: owner)
        XCTAssertEqual(profile["displayName"], .string("Renamed issuer"))
    }

    func testStoredCellEncodingIsCanonical() throws {
        var payload = [String: Int]()
        for index in (0..<64).reversed() {
            payload["key-\(index)"] = index
        }
        let encoded = try CellJSONCoder.encodeCell(cellClassName: "Payload", cell: payload)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let canonical = try encoder.encode(TypedCell(cellTypeString: "Payload", cell: payload))
        XCTAssertEqual(encoded, canonical, "Stored Cells must encode with sorted keys")
    }

    // MARK: - Helpers

    /// Restates one policy and one issuer the way CellScaffold's payment
    /// bootstrap does on every start.
    private func seedLikeAHostStart(_ cell: TrustedIssuerCell, owner: Identity) async throws {
        let policy = try await cell.set(
            keypath: "trustedIssuers.policy.upsert",
            value: .object([
                "contextId": .string("payment-context"),
                "displayName": .string("Payment issuer policy"),
                "claimSchema": .object([
                    "credentialType": .string("PaymentAccessCredential"),
                    "subjectPath": .string("credentialSubject.payment.policyContext"),
                    "operator": .string("="),
                    "expectedValue": .string("payment-access")
                ]),
                "threshold": .float(0.6),
                "requireRevocationCheck": .bool(false),
                "requireSubjectBinding": .bool(true),
                "requireIndependentSources": .integer(0),
                "maxGraphDepth": .integer(1),
                "acceptedIssuerKinds": .list([.string("payment-gate")]),
                "acceptedDidMethods": .list([.string("did:key")]),
                "timeDecayHalfLifeDays": .float(30),
                "maximumCredentialAgeSeconds": .float(3_600),
                "status": .string("active")
            ]),
            requester: owner
        )
        guard case .object = policy else {
            return XCTFail("Expected the stored policy, got \(String(describing: policy))")
        }
        let issuer = try await cell.set(
            keypath: "trustedIssuers.issuer.upsert",
            value: .object([
                "issuerId": .string(Self.issuerID),
                "displayName": .string("PaymentGate issuer"),
                "issuerKind": .string("payment-gate"),
                "baseWeight": .float(1.0),
                "contexts": .list([.string("payment-context")]),
                "metadata": .object([
                    "source": .string("host runtime payment bootstrap"),
                    "policyContext": .string("payment-access")
                ]),
                "status": .string("active")
            ]),
            requester: owner
        )
        guard case .object = issuer else {
            return XCTFail("Expected the stored issuer profile, got \(String(describing: issuer))")
        }
    }

    private func makePersistentCell() async throws -> (TrustedIssuerCell, Identity) {
        let vault = MockIdentityVault()
        CellBase.defaultIdentityVault = vault
        CellBase.defaultCellResolver = CellResolver.sharedInstance
        let resolvedOwner = await vault.identity(for: "private", makeNewIfNotFound: true)
        let owner = try XCTUnwrap(resolvedOwner)
        let cell = await TrustedIssuerCell(owner: owner)
        cell.persistancy = .persistant
        return (cell, owner)
    }

    private func waitUntilAWriteIsHeld() async throws {
        for _ in 0..<500 where storage.holdsAWrite == false {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(storage.holdsAWrite, "The first write never reached storage")
    }

    private func storedAttestation(
        _ attestationId: String,
        in cell: TrustedIssuerCell,
        requester: Identity
    ) async throws -> Object {
        let attestations = try await cell.get(keypath: "trustedIssuers.attestations", requester: requester)
        guard case let .list(list) = attestations else {
            XCTFail("Expected the attestation list, got \(String(describing: attestations))")
            return [:]
        }
        for entry in list {
            if case let .object(attestation) = entry, attestation["attestationId"] == .string(attestationId) {
                return attestation
            }
        }
        XCTFail("Attestation \(attestationId) is not in storage")
        return [:]
    }

    /// Replaces the value of the first `key` found anywhere in a JSON document.
    private static func replacingValue(forKey key: String, with replacement: String, in data: Data) throws -> Data {
        func rewrite(_ value: Any, replaced: inout Bool) -> Any {
            if var dictionary = value as? [String: Any] {
                if dictionary[key] != nil, replaced == false {
                    dictionary[key] = replacement
                    replaced = true
                    return dictionary
                }
                for (name, child) in dictionary where replaced == false {
                    dictionary[name] = rewrite(child, replaced: &replaced)
                }
                return dictionary
            }
            if let array = value as? [Any] {
                return array.map { rewrite($0, replaced: &replaced) }
            }
            return value
        }
        var replaced = false
        let rewritten = rewrite(try JSONSerialization.jsonObject(with: data), replaced: &replaced)
        guard replaced else {
            return data
        }
        return try JSONSerialization.data(withJSONObject: rewritten)
    }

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
        let utility = TypedCellUtility(storage: storage)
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
