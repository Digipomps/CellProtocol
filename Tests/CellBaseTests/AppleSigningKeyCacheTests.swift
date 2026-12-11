// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
import Security
import LocalAuthentication
@testable import CellApple
@testable import CellBase
import enum CellApple.IdentityVaultError

final class AppleSigningKeyCacheTests: XCTestCase {
    private func key() throws -> SecKey {
        var error: Unmanaged<CFError>?
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256
        ]
        // No permanent key, application tag or user keychain access.
        return try XCTUnwrap(SecKeyCreateRandomKey(attributes as CFDictionary, &error))
    }

    private func fixture(_ key: SecKey) throws -> VaultIdentity {
        var value = VaultIdentity()
        value.identityContext = "cache-test"
        value.privateKeyApplicationTag = "cache-test-\(UUID().uuidString)"
        let publicKey = try XCTUnwrap(SecKeyCopyPublicKey(key))
        value.publicKey = try XCTUnwrap(SecKeyCopyExternalRepresentation(publicKey, nil) as Data?)
        _ = value.normalizeAppleSigningMetadata()
        return value
    }

    func testRepeatedIdentityReadsAndSigningReadOneReference() async throws {
        let key = try key()
        let stored = try fixture(key)
        let vault = IdentityVault(signingKeyReader: { _, _ in key }, identities: [stored])
        for _ in 0..<100 {
            let identity = await vault.identity(for: "cache-test", makeNewIfNotFound: false)
            XCTAssertEqual(identity?.publicSecureKey?.compressedKey, stored.publicKey)
        }
        let byUUID = await vault.identity(forUUID: stored.uuid)
        let identity = try XCTUnwrap(byUUID)
        let message = Data("cache-preserves-signing".utf8)
        let signature = try await vault.signMessageForIdentity(messageData: message, identity: identity)
        let verified = try await vault.verifySignature(signature: signature, messageData: message, for: identity)
        let reads = await vault.signingKeyReadCount
        XCTAssertTrue(verified)
        XCTAssertEqual(reads, 1)
    }

    func testConcurrentIdentityReadersShareOneReference() async throws {
        let key = try key()
        let stored = try fixture(key)
        let vault = IdentityVault(signingKeyReader: { _, _ in key }, identities: [stored])
        let successes = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<64 {
                group.addTask { await vault.identity(forUUID: stored.uuid) != nil }
            }
            var count = 0
            for await success in group { if success { count += 1 } }
            return count
        }
        let reads = await vault.signingKeyReadCount
        XCTAssertEqual(successes, 64)
        XCTAssertEqual(reads, 1)
    }

    func testAuthenticationFailureDoesNotRegenerateAndCanRetry() async throws {
        let key = try key()
        let stored = try fixture(key)
        var calls = 0 // Reader is invoked synchronously by this vault actor only.
        let vault = IdentityVault(signingKeyReader: { _, _ in
            calls += 1
            if calls == 1 { throw KeychainError.unhandledError(status: errSecUserCanceled) }
            return key
        }, identities: [stored])
        let refused = await vault.identity(forUUID: stored.uuid)
        let retried = await vault.identity(forUUID: stored.uuid)
        let reads = await vault.signingKeyReadCount
        XCTAssertNil(refused)
        XCTAssertEqual(retried?.uuid, stored.uuid)
        XCTAssertEqual(retried?.publicSecureKey?.compressedKey, stored.publicKey)
        XCTAssertEqual(reads, 2)
    }

    func testMetadataUpdateInvalidatesHealthCheckButRetainsReference() async throws {
        let key = try key()
        let stored = try fixture(key)
        let vault = IdentityVault(signingKeyReader: { _, _ in key }, identities: [stored])
        let initial = await vault.identity(forUUID: stored.uuid)
        let identity = try XCTUnwrap(initial)
        let other = try fixture(self.key())
        identity.publicSecureKey = other.publicSecureKey
        await vault.saveIdentity(identity)
        let repaired = await vault.identity(forUUID: stored.uuid)
        let reads = await vault.signingKeyReadCount
        XCTAssertEqual(repaired?.publicSecureKey?.compressedKey, stored.publicKey)
        XCTAssertEqual(reads, 1)
    }

    func testMigrationAuthenticationFailurePreservesRecord() async throws {
        let stored = try fixture(key())
        let vault = IdentityVault(signingKeyReader: { _, _ in
            throw KeychainError.unhandledError(status: errSecAuthFailed)
        }, identities: [stored])
        let (migrated, changed) = await vault.migrateLoadedVaultIdentities([stored])
        XCTAssertFalse(changed)
        XCTAssertEqual(migrated.first?.publicKey, stored.publicKey)
        XCTAssertEqual(migrated.first?.privateKeyApplicationTag, stored.privateKeyApplicationTag)
        XCTAssertEqual(migrated.first?.keyAgreementPublicKey, stored.keyAgreementPublicKey)
    }

    func testFailedRebindKeepsOriginalIdentity() async throws {
        let key = try key(), stored = try fixture(key)
        var reads = 0
        let vault = IdentityVault(signingKeyReader: { _, _ in
            reads += 1
            if reads == 1 { throw KeychainError.unhandledError(status: errSecUserCanceled) }
            return key
        }, identities: [stored])
        var replacement = Identity(UUID().uuidString, displayName: "replacement", identityVault: vault)
        await vault.addIdentity(identity: &replacement, for: "cache-test")
        let original = await vault.identity(for: "cache-test", makeNewIfNotFound: false)
        let absent = await vault.identity(forUUID: replacement.uuid)
        XCTAssertEqual(original?.uuid, stored.uuid)
        XCTAssertEqual(original?.publicSecureKey?.compressedKey, stored.publicKey)
        XCTAssertNil(absent)
    }

    func testVaultSwitchAwayAndBackInvalidatesReferences() async throws {
        let previous = CellBase.defaultIdentityVault
        defer { CellBase.defaultIdentityVault = previous }
        let key = try key()
        let stored = try fixture(key)
        let vault = IdentityVault(signingKeyReader: { _, _ in key }, identities: [stored])
        CellBase.defaultIdentityVault = vault
        _ = await vault.identity(forUUID: stored.uuid)
        CellBase.defaultIdentityVault = nil
        CellBase.defaultIdentityVault = vault
        _ = await vault.identity(forUUID: stored.uuid)
        let reads = await vault.signingKeyReadCount
        XCTAssertEqual(reads, 2)
    }

    func testMissingAndErrorResultsAreNotCached() throws {
        var cache = SigningKeyReferenceCache()
        let tag = UUID().uuidString
        let key = try key()
        XCTAssertNil(try cache.entry(for: tag) { nil })
        XCTAssertThrowsError(try cache.entry(for: tag) { throw KeychainError.unhandledError(status: errSecAuthFailed) })
        XCTAssertNotNil(try cache.entry(for: tag) { key })
        XCTAssertNotNil(try cache.entry(for: tag) { XCTFail("Must reuse successful reference"); return nil })
        XCTAssertEqual(cache.readCount, 3)
    }

    func testMutationInvalidatesOnlyItsTagIncludingDeletion() throws {
        var cache = SigningKeyReferenceCache()
        let tag = UUID().uuidString, otherTag = UUID().uuidString
        let oldKey = try key(), newKey = try key()
        let original = try XCTUnwrap(cache.entry(for: tag) { oldKey })
        _ = try cache.entry(for: otherTag) { oldKey }
        SigningKeyMutations.begin(tag)
        XCTAssertThrowsError(try cache.entry(for: tag) { XCTFail("Mutation in progress"); return newKey })
        SigningKeyMutations.end(tag)
        // Simulates the keychain's authoritative missing-item response after deletion.
        XCTAssertNil(try cache.entry(for: tag) { nil })
        let replacement = try XCTUnwrap(cache.entry(for: tag) { newKey })
        XCTAssertNotEqual(replacement.publicKey, original.publicKey)
        _ = try cache.entry(for: otherTag) { XCTFail("Unrelated key invalidated"); return nil }
        XCTAssertEqual(cache.readCount, 4)
    }

    func testMutationDuringLookupCannotPublishOldReference() throws {
        var cache = SigningKeyReferenceCache()
        let tag = UUID().uuidString, key = try key()
        XCTAssertThrowsError(try cache.entry(for: tag) {
            SigningKeyMutations.begin(tag)
            SigningKeyMutations.end(tag)
            return key
        })
        XCTAssertEqual(cache.count, 0)
        XCTAssertNotNil(try cache.entry(for: tag) { key })
        XCTAssertEqual(cache.readCount, 2)
    }

    func testExplicitInvalidationAndFreshVaultEachReadAgain() async throws {
        let key = try key(), stored = try fixture(key)
        let first = IdentityVault(signingKeyReader: { _, _ in key }, identities: [stored])
        _ = await first.identity(forUUID: stored.uuid)
        await first.invalidateSigningKeyCache()
        _ = await first.identity(forUUID: stored.uuid)
        let second = IdentityVault(signingKeyReader: { _, _ in key }, identities: [stored])
        _ = await second.identity(forUUID: stored.uuid)
        let firstReads = await first.signingKeyReadCount, secondReads = await second.signingKeyReadCount
        XCTAssertEqual(firstReads, 2)
        XCTAssertEqual(secondReads, 1)
    }

    func testMutationBetweenMetadataAndHealthCannotBlessOldPublicKey() async throws {
        let oldKey = try key(), newKey = try key()
        let stored = try fixture(oldKey), replacement = try fixture(newKey)
        let tag = try XCTUnwrap(stored.privateKeyApplicationTag)
        var replaced = false
        let vault = IdentityVault(signingKeyReader: { _, _ in replaced ? newKey : oldKey }, identities: [stored], didReadSigningMetadata: {
            if !replaced {
                SigningKeyMutations.begin(tag)
                replaced = true
                SigningKeyMutations.end(tag)
            }
        })
        let stale = await vault.identity(forUUID: stored.uuid)
        XCTAssertNil(stale, "Mixed key revisions must not be memoized as healthy")
        let retried = await vault.identity(forUUID: stored.uuid)
        XCTAssertEqual(retried?.publicSecureKey?.compressedKey, replacement.publicKey)
        let reads = await vault.signingKeyReadCount
        XCTAssertEqual(reads, 2)
    }

    func testChangedKeyCannotSignUnderOldPublicMetadata() async throws {
        let oldKey = try key(), newKey = try key()
        let stored = try fixture(oldKey)
        let vault = IdentityVault(signingKeyReader: { _, _ in newKey }, identities: [stored])
        do {
            _ = try await vault.signMessageForVaultIdentity(messageData: Data("message".utf8), vaultIdentity: stored)
            XCTFail("A new key must not sign as the old fingerprint")
        } catch IdentityVaultError.signingFailed {
            // Expected: proof is refused until the identity is reconciled.
        }
    }
}
