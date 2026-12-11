// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@testable import CellBase

final class NamedResolveOwnerRefreshTests: XCTestCase {
    private var previousVault: IdentityVaultProtocol?

    override func setUp() {
        super.setUp()
        previousVault = CellBase.defaultIdentityVault
    }

    override func tearDown() {
        CellBase.defaultIdentityVault = previousVault
        super.tearDown()
    }

    private func add(_ count: Int, domain: String, to auditor: ResolverAuditor) async throws {
        for _ in 0..<count {
            let resolve = try await CellResolve(
                name: UUID().uuidString, cellType: GeneralCell.self,
                identityDomain: domain, resolver: CellResolver.sharedInstance
            )
            try await auditor.storeNamedResolve(resolve: resolve)
        }
    }

    func testOneLookupPerDomainAndNoRepeatedBootstrapSweep() async throws {
        let vault = CountingOwnerVault()
        CellBase.defaultIdentityVault = vault
        let auditor = ResolverAuditor(), refresh = NamedResolveOwnerRefresh()
        try await add(12, domain: "shared", to: auditor)
        try await add(4, domain: "separate", to: auditor)
        await vault.resetCounts()
        await refresh.refresh(auditor: auditor, onlyIfNeeded: true)
        await refresh.refresh(auditor: auditor, onlyIfNeeded: true)
        let counts = await vault.counts
        XCTAssertEqual(counts, ["shared": 1, "separate": 1])
        let resolves = await auditor.namedResolves()
        for resolve in resolves {
            let expected = await vault.identity(for: resolve.identityDomain, makeNewIfNotFound: false)
            XCTAssertEqual(resolve.owner.uuid, expected?.uuid)
        }
    }

    func testFailedDomainIsRetriedInsteadOfMarkedComplete() async throws {
        let vault = CountingOwnerVault()
        CellBase.defaultIdentityVault = vault
        let auditor = ResolverAuditor(), refresh = NamedResolveOwnerRefresh()
        try await add(3, domain: "shared", to: auditor)
        await vault.resetCounts()
        await vault.setUnavailable(true)
        await refresh.refresh(auditor: auditor, onlyIfNeeded: true)
        await vault.setUnavailable(false)
        await refresh.refresh(auditor: auditor, onlyIfNeeded: true)
        let counts = await vault.counts
        XCTAssertEqual(counts["shared"], 2)
    }

    func testNewRegistrationsInvalidateCompletedSweep() async throws {
        let vault = CountingOwnerVault()
        CellBase.defaultIdentityVault = vault
        let auditor = ResolverAuditor(), refresh = NamedResolveOwnerRefresh()
        try await add(1, domain: "first", to: auditor)
        await refresh.refresh(auditor: auditor, onlyIfNeeded: true)
        try await add(1, domain: "later", to: auditor)
        await vault.resetCounts()
        await refresh.refresh(auditor: auditor, onlyIfNeeded: true)
        let counts = await vault.counts
        XCTAssertEqual(counts, ["first": 1, "later": 1])
    }

    func testLateOldVaultResultCannotOverwriteNewOwners() async throws {
        let old = CountingOwnerVault(), new = CountingOwnerVault()
        CellBase.defaultIdentityVault = old
        let auditor = ResolverAuditor(), refresh = NamedResolveOwnerRefresh()
        try await add(2, domain: "shared", to: auditor)
        let started = expectation(description: "old vault lookup held")
        await old.pauseNextLookup(started)
        let oldRefresh = Task { await refresh.refresh(auditor: auditor, onlyIfNeeded: true) }
        await fulfillment(of: [started], timeout: 2)
        CellBase.defaultIdentityVault = new
        await refresh.refresh(auditor: auditor, onlyIfNeeded: true)
        let newOwner = await new.identity(for: "shared", makeNewIfNotFound: false)
        await old.releaseLookup()
        await oldRefresh.value
        let resolves = await auditor.namedResolves()
        XCTAssertTrue(resolves.allSatisfy { $0.owner === newOwner })
        await new.resetCounts()
        await refresh.refresh(auditor: auditor, onlyIfNeeded: true)
        let counts = await new.counts
        XCTAssertTrue(counts.isEmpty, "Late old completion must not invalidate the new completion")
    }

    func testConcurrentBootstrapRequestsShareLookup() async throws {
        let vault = CountingOwnerVault()
        CellBase.defaultIdentityVault = vault
        let auditor = ResolverAuditor(), refresh = NamedResolveOwnerRefresh()
        try await add(10, domain: "shared", to: auditor)
        await vault.resetCounts()
        let started = expectation(description: "lookup held")
        await vault.pauseNextLookup(started)
        let first = Task { await refresh.refresh(auditor: auditor, onlyIfNeeded: true) }
        await fulfillment(of: [started], timeout: 2)
        let others = (0..<20).map { _ in Task { await refresh.refresh(auditor: auditor, onlyIfNeeded: true) } }
        await vault.releaseLookup()
        await first.value
        for task in others { await task.value }
        let counts = await vault.counts
        XCTAssertEqual(counts["shared"], 1)
    }

    func testVaultSwitchIsRefreshedWithoutAnotherBootstrapCaller() async throws {
        let old = CountingOwnerVault(), new = CountingOwnerVault()
        CellBase.defaultIdentityVault = old
        let auditor = ResolverAuditor(), refresh = NamedResolveOwnerRefresh()
        try await add(1, domain: "shared", to: auditor)
        let started = expectation(description: "old lookup held")
        await old.pauseNextLookup(started)
        let request = Task { await refresh.refresh(auditor: auditor, onlyIfNeeded: true) }
        await fulfillment(of: [started], timeout: 2)
        CellBase.defaultIdentityVault = new
        await old.releaseLookup()
        await request.value
        let newOwner = await new.identity(for: "shared", makeNewIfNotFound: false)
        let resolves = await auditor.namedResolves()
        XCTAssertNotNil(newOwner)
        XCTAssertTrue(resolves.allSatisfy { $0.owner === newOwner })
    }
}

private actor CountingOwnerVault: IdentityVaultProtocol {
    private let base = MockIdentityVault()
    private(set) var counts: [String: Int] = [:]
    private var unavailable = false
    private var held: CheckedContinuation<Void, Never>?
    private var started: XCTestExpectation?

    func resetCounts() { counts.removeAll() }
    func setUnavailable(_ value: Bool) { unavailable = value }
    func pauseNextLookup(_ started: XCTestExpectation) { self.started = started }
    func releaseLookup() { held?.resume(); held = nil }

    func identity(for identityContext: String, makeNewIfNotFound: Bool) async -> Identity? {
        counts[identityContext, default: 0] += 1
        if let started {
            self.started = nil
            await withCheckedContinuation { held = $0; started.fulfill() }
        }
        if unavailable { return nil }
        return await base.identity(for: identityContext, makeNewIfNotFound: makeNewIfNotFound)
    }

    func initialize() async -> IdentityVaultProtocol { self }
    func addIdentity(identity: inout Identity, for identityContext: String) async {
        await base.addIdentity(identity: &identity, for: identityContext)
    }
    func saveIdentity(_ identity: Identity) async { await base.saveIdentity(identity) }
    func signMessageForIdentity(messageData: Data, identity: Identity) async throws -> Data {
        try await base.signMessageForIdentity(messageData: messageData, identity: identity)
    }
    func verifySignature(signature: Data, messageData: Data, for identity: Identity) async throws -> Bool {
        try await base.verifySignature(signature: signature, messageData: messageData, for: identity)
    }
    func randomBytes64() async -> Data? { await base.randomBytes64() }
    func aquireKeyForTag(tag: String) async throws -> (key: String, iv: String) {
        try await base.aquireKeyForTag(tag: tag)
    }
}
