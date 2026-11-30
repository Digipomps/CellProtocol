// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@testable import CellBase
#if os(macOS)
#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif

/// purpose://candidate.entitetsutvidelse.any-scaffold, security.
/// A UUID is a name anyone can write down. An anchor made for another key
/// under an owner's UUID is another entity: it gets no way into what the
/// owner owns, and it takes nothing away from the owner's own links.
final class EntityAnchorOwnerKeyBindingTests: XCTestCase {
    private typealias Support = EntityExtensionTestSupport
    private var previousVault: IdentityVaultProtocol?
    private var previousDocumentRoot: String?
    private var previousResolver: CellResolverProtocol?
    private var previousKey: Data?
    private var previousDebug = false
    private var root: URL!

    override func setUp() async throws {
        previousVault = CellBase.defaultIdentityVault
        previousDocumentRoot = CellBase.documentRootPath
        previousResolver = CellBase.defaultCellResolver
        previousKey = CellBase.persistedCellMasterKey
        previousDebug = CellBase.debugValidateAccessForEverything
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("entity-owner-key-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        CellBase.documentRootPath = root.path
        CellBase.persistedCellMasterKey = Data(repeating: 0x67, count: 32)
        CellBase.defaultCellResolver = MockCellResolver()
        CellBase.defaultIdentityVault = MockIdentityVault()
        CellBase.debugValidateAccessForEverything = false
    }

    override func tearDown() async throws {
        CellBase.defaultIdentityVault = previousVault
        CellBase.documentRootPath = previousDocumentRoot
        CellBase.defaultCellResolver = previousResolver
        CellBase.persistedCellMasterKey = previousKey
        CellBase.debugValidateAccessForEverything = previousDebug
        await IdentityLinkRuntimePolicy.shared.reset()
        try? FileManager.default.removeItem(at: root)
    }

    private enum Scaffold: String, CaseIterable {
        case local = "CellApple (personlig scaffold)"
        case cloud = "CellVapor (skyscaffold)"

        func anchor(owner: Identity) async -> GeneralCell {
            switch self {
            case .local: return await AppleEntityAnchorCell(owner: owner)
            case .cloud: return await VaporEntityAnchorCell(owner: owner)
            }
        }
    }

    private func action(_ keypath: String, _ value: ValueType, on anchor: GeneralCell, by requester: Identity) async throws -> Object {
        guard case let .object(object)? = try await anchor.set(keypath: keypath, value: value, requester: requester) else {
            throw NSError(domain: "EntityAnchorOwnerKeyBindingTests", code: 1)
        }
        return object
    }

    private func link(_ holder: Identity, on anchor: GeneralCell, by owner: Identity) async throws -> Object {
        let envelope = try await Support.completionEnvelope(
            issuer: owner, holder: holder, domains: [anchor.identityDomain], scopes: [IdentityLinkScope.sameEntity])
        return try await action("identityLinks.completeEnrollment",
            try IdentityLinkProtocolService.value(from: envelope), on: anchor, by: owner)
    }

    /// The owner's UUID, another key, and a vault that can sign with it.
    private func squatter(on uuid: String) async -> (owner: Identity, accomplice: Identity) {
        let vault = EphemeralIdentityVault()
        var owner = Identity(uuid, displayName: "squatter", identityVault: nil)
        await vault.addIdentity(identity: &owner, for: "private")
        var accomplice = Identity(UUID().uuidString, displayName: "accomplice", identityVault: nil)
        await vault.addIdentity(identity: &accomplice, for: "accomplice")
        return (owner, accomplice)
    }

    func testAnAnchorForAnotherKeyUnderTheOwnersUUIDOpensNothingOfTheOwners() async throws {
        for scaffold in Scaffold.allCases {
            let tag = "[\(scaffold.rawValue)] owner-key binding"
            let entity = await SimulatedEntity.make("victim-\(scaffold)")
            let anchor = await scaffold.anchor(owner: entity.owner)
            _ = try await action("identityLinks.genesis", .string("onboarding"), on: anchor, by: entity.owner)
            let phone = await entity.identity("phone")
            let linked = try await link(phone, on: anchor, by: entity.owner)
            XCTAssertEqual(linked["status"], .string("completed"), "\(tag): \(linked)")
            let notes = await GeneralCell(owner: entity.owner)
            let before = await notes.authorizationDecision(requestedAccess: "r---", at: "note", for: phone)
            XCTAssertTrue(before.allowed, "\(tag): \(before.reason)")

            let mallory = await squatter(on: entity.owner.uuid)
            XCTAssertEqual(mallory.owner.uuid, entity.owner.uuid, tag)
            XCTAssertNotEqual(mallory.owner.publicSecureKey?.compressedKey, entity.owner.publicSecureKey?.compressedKey, tag)

            // The same host makes an anchor for Mallory's key, and she links a key of her own on it.
            let squat = await scaffold.anchor(owner: mallory.owner)
            _ = try await action("identityLinks.genesis", .string("onboarding"), on: squat, by: mallory.owner)
            let hers = try await link(mallory.accomplice, on: squat, by: mallory.owner)
            XCTAssertEqual(hers["status"], .string("completed"), "\(tag): \(hers)")

            // Nothing the real owner owns is opened, on the cell or on the anchor.
            for intruder in [mallory.owner, mallory.accomplice] {
                let cell = await notes.authorizationDecision(requestedAccess: "r---", at: "note", for: intruder)
                XCTAssertFalse(cell.allowed, "\(tag) \(intruder.displayName): \(cell.reason)")
                let entityData = await anchor.authorizationDecision(requestedAccess: "r---", at: "person", for: intruder)
                XCTAssertFalse(entityData.allowed, "\(tag) \(intruder.displayName): \(entityData.reason)")
            }
            // And the owner's own link stands.
            let after = await notes.authorizationDecision(requestedAccess: "r---", at: "note", for: phone)
            XCTAssertTrue(after.allowed, "\(tag): \(after.reason)")
            let owner = await notes.authorizationDecision(requestedAccess: "r---", at: "note", for: entity.owner)
            XCTAssertTrue(owner.allowed, "\(tag): \(owner.reason)")
            await IdentityLinkRegistry.shared.clear(ownerUUID: entity.owner.uuid)
        }
    }

    func testAKeyThatTookTheUUIDFirstGetsNoWayIntoTheLaterOwnersCells() async throws {
        for scaffold in Scaffold.allCases {
            let tag = "[\(scaffold.rawValue)] owner-key binding, squatter first"
            let entity = await SimulatedEntity.make("late-\(scaffold)")
            let mallory = await squatter(on: entity.owner.uuid)

            // Mallory is here first, with an anchor and a linked key of her own.
            let squat = await scaffold.anchor(owner: mallory.owner)
            _ = try await action("identityLinks.genesis", .string("onboarding"), on: squat, by: mallory.owner)
            let linked = try await link(mallory.accomplice, on: squat, by: mallory.owner)
            XCTAssertEqual(linked["status"], .string("completed"), "\(tag): \(linked)")

            // A cell the real owner owns on this host stays closed to both of her keys.
            let notes = await GeneralCell(owner: entity.owner)
            for intruder in [mallory.owner, mallory.accomplice] {
                let decision = await notes.authorizationDecision(requestedAccess: "r---", at: "note", for: intruder)
                XCTAssertFalse(decision.allowed, "\(tag) \(intruder.displayName): \(decision.reason)")
            }
            // Mallory's keys are one entity among themselves, in cells she owns.
            let hers = await GeneralCell(owner: mallory.owner)
            let own = await hers.authorizationDecision(requestedAccess: "r---", at: "note", for: mallory.accomplice)
            XCTAssertTrue(own.allowed, "\(tag): \(own.reason)")
            await IdentityLinkRegistry.shared.clear(ownerUUID: entity.owner.uuid)
        }
    }

    func testTheRegistryFilesAnEntityByItsWholeOwnerKey() async throws {
        let registry = IdentityLinkRegistry()
        let entity = await SimulatedEntity.make("registry")
        let phone = await entity.identity("phone")
        let ownerKey = try IdentityLinkProtocolService.descriptor(for: entity.owner)
        let completion = try await IdentityLinkProtocolService.verifyCompletion(
            try await Support.completionEnvelope(issuer: entity.owner, holder: phone, domains: ["private"], scopes: [IdentityLinkScope.sameEntity]))
        let registered = await registry.register(owner: ownerKey, completion: completion)
        XCTAssertTrue(registered)

        let mallory = await squatter(on: entity.owner.uuid)
        let otherKey = try IdentityLinkProtocolService.descriptor(for: mallory.owner)
        let theirs = try await IdentityLinkProtocolService.verifyCompletion(
            try await Support.completionEnvelope(issuer: mallory.owner, holder: mallory.accomplice, domains: ["private"], scopes: [IdentityLinkScope.sameEntity]))
        // Everything an anchor for the other key can write: none of it lands with the owner.
        await registry.restore(owner: otherKey, records: [theirs.record])
        await registry.register(owner: otherKey, completion: theirs)
        await registry.revoke(owner: otherKey, linkID: completion.record.linkID, revokedAt: "2026-11-30T00:00:00Z")

        func link(_ owner: IdentityPublicKeyDescriptor, _ requester: Identity) async -> IdentityLinkRecord? {
            await registry.sameEntityLink(
                owner: owner, requesterUUID: requester.uuid,
                requesterSigningKey: requester.publicSecureKey?.compressedKey, domain: "private")
        }
        let ownersPhone = await link(ownerKey, phone)
        XCTAssertEqual(ownersPhone?.linkID, completion.record.linkID)
        let ownersAccomplice = await link(ownerKey, mallory.accomplice)
        XCTAssertNil(ownersAccomplice)
        let theirAccomplice = await link(otherKey, mallory.accomplice)
        XCTAssertEqual(theirAccomplice?.linkID, theirs.record.linkID)
        let theirPhone = await link(otherKey, phone)
        XCTAssertNil(theirPhone)

        // An agreement given to the owner key is not inherited by the other entity's keys.
        let crossed = await registry.sameEntityMatch(
            requesterUUID: mallory.accomplice.uuid, requesterSigningKey: mallory.accomplice.publicSecureKey?.compressedKey,
            subjectUUID: entity.owner.uuid, subjectSigningKey: ownerKey.publicKey, domain: "private")
        XCTAssertNil(crossed)
        let own = await registry.sameEntityMatch(
            requesterUUID: phone.uuid, requesterSigningKey: phone.publicSecureKey?.compressedKey,
            subjectUUID: entity.owner.uuid, subjectSigningKey: ownerKey.publicKey, domain: "private")
        XCTAssertEqual(own?.requesterLinkID, completion.record.linkID)

        // What a host filed under the bare UUID for one key is not found for the other.
        let legacy = IdentityLinkRegistry()
        await legacy.bindOwnerKey(ownerUUID: otherKey.uuid, descriptor: otherKey)
        await legacy.register(ownerUUID: otherKey.uuid, completion: theirs)
        let viaBareName = await legacy.sameEntityLink(
            owner: ownerKey, requesterUUID: mallory.accomplice.uuid,
            requesterSigningKey: mallory.accomplice.publicSecureKey?.compressedKey, domain: "private")
        XCTAssertNil(viaBareName)
    }

    func testAHostThatHoldsTheOwnerKeyListsThatOwnersLinksOnly() async throws {
        let registry = IdentityLinkRegistry()
        let entity = await SimulatedEntity.make("listing")
        let phone = await entity.identity("phone")
        let ownerKey = try IdentityLinkProtocolService.descriptor(for: entity.owner)
        let completion = try await IdentityLinkProtocolService.verifyCompletion(
            try await Support.completionEnvelope(issuer: entity.owner, holder: phone, domains: ["private"], scopes: [IdentityLinkScope.sameEntity]))
        await registry.register(owner: ownerKey, completion: completion)

        // An anchor for another key under the same UUID files after the owner's.
        let mallory = await squatter(on: entity.owner.uuid)
        let otherKey = try IdentityLinkProtocolService.descriptor(for: mallory.owner)
        let theirs = try await IdentityLinkProtocolService.verifyCompletion(
            try await Support.completionEnvelope(issuer: mallory.owner, holder: mallory.accomplice, domains: ["private"], scopes: [IdentityLinkScope.sameEntity]))
        await registry.register(owner: otherKey, completion: theirs)

        let owners = await registry.activeLinks(owner: ownerKey)
        XCTAssertEqual(owners.map(\.linkID), [completion.record.linkID])
        let others = await registry.activeLinks(owner: otherKey)
        XCTAssertEqual(others.map(\.linkID), [theirs.record.linkID])
    }
}
#endif
